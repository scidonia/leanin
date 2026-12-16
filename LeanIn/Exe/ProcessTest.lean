module

import LeanIn
import LeanIn.Sched.LaneProvenance
import LeanIn.Net.Pipe
import LeanIn.Net.Process

/-!
# The test-only client for the subprocess contract

`lake exe processTest c1 <report-dir> <self>`, and likewise `c2`, `c3`, `c4`, `c5`, `c6`, `c7` and `c9`, drive
the public `LeanIn.Net.Process` surface. It is a test driver, not library surface: it prints `|`-separated
records and `tests/process-contract.sh` owns the assertions. The same executable, invoked in one of its `child`
modes, is the short-lived child fixture those modes spawn; no shell, network, model, or clock is involved.
The long-lived child blocks on a FIFO whose writer the driver holds through kill and reap; if the driver
fails, the writer closes and the child reads EOF and exits.

The child is always named by the absolute executable path the fixture is given, so a supplied environment that
replaces `PATH` cannot change which file is executed. The two launch routes are the caller's own registered
carrier loop (`Runtime.run`, or `Runtime.runOn` against a loop the driver owns) and, with no loop registered, the
default libuv context pumped by `Runtime.Io.driveOnce`.

Child modes:

* `child exit <status>` — exit with the given decimal status;
* `child block <fifo>` — open the named FIFO for reading and wait for the parent's writer to close; the
  driver holds that writer through kill and reap, so a failed driver releases the child by EOF;
* `child echo` — write one fixed banner on stderr, then echo every byte read from stdin to stdout until stdin
  ends;
* `child echo3 <nbytes>` — read exactly `nbytes` from stdin, write them back to stdout, write one fixed banner
  on stderr, and exit 0;
* `child env <report> <key>...` — write one `env|<key>|<1|0>|<value>` line per key to the report file, reading
  each value from the child's own environment.

Driver records, one line each and flushed:

* `process|spawn|route=<route>|case=<label>|result=ok|pid=<decimal>`;
* `process|spawn|route=<route>|case=<label>|result=spawnFailed|status=<decimal>|name=<text>`;
* `process|spawn|route=<route>|case=<label>|result=refused` (an invalid environment entry; no `pid`);
* `process|serve|route=<route>|case=<label>|result=ok`;
* `process|serve|route=<route>|case=<label>|result=refused|message=<text>`;
* `process|wait|route=<route>|case=<label>|result=exited|status=<decimal>`;
* `process|wait|route=<route>|case=<label>|result=signalled|signal=<decimal>`;
* `process|kill|route=<route>|case=<label>|signal=<decimal>|result=ok`;
* `process|env|route=<route>|control=sentinel|present=1|value=<text>`;
* `process|env|route=<route>|case=<case>|variable=<name>|present=<0|1>|value=<text>`;
* `process|release|route=<route>|attempt=1|result=refused|pid=<decimal>|message=<text>`;
* `process|release|route=<route>|attempt=2|result=ok`;
* `process|stdio|route=<route>|case=<label>|op=bytes|channel=<stdout|stderr>|bytes=<hex>`;
* `process|stdio|route=<route>|case=<label>|op=write|channel=stdin|bytes=<hex>|accepted=<decimal>`;
* `process|stdio|route=<route>|case=<label>|op=close|channel=<channel>|result=ok`;
* `process|stdio|route=<route>|case=<label>|op=eof|channel=<channel>|after=<decimal>|chunks=<decimal>`.
* `process|spawn|route=<route>|case=<label>|result=ok|pid=<decimal>|stdin=<some|none>|stdout=<some|none>|stderr=<some|none>`
  — the sf modes bind each stdio accessor's kind on the spawn record (`some` managed pipe, `none` caller-owned
  inherited descriptor); the sf modes take the inherited descriptor number as their last argument.

An invalid environment entry is refused locally with the `result=refused` record; a spawn failure or a produced
process for that entry makes the driver exit nonzero. An operation refused while the driver records it is
reported on stderr as `processTest|<mode>|error=<text>`
with exit 1; a premise the executable cannot establish exits 2.
-/

open LeanIn

namespace ProcessTest

abbrev Stream := LeanIn.Net.ConnectedStream IO.Error LeanIn.Runtime.Conn

/-- A failure the driver reports apart: a premise it could not set up, or a public operation's refusal. -/
private inductive ScenarioFailure where
  | setup (text : String)
  | scenario (text : String)

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def sanitize (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

/-- The fixed 32-byte payload the stdio scenarios exchange; every byte is printable ASCII. -/
private def stdioPayload : ByteArray := "0123456789abcdef0123456789abcdef".toUTF8

/-- The fixed banner the echo child writes on stderr, distinct from every byte of the payload. -/
private def stderrBanner : String := "process-test-stderr-banner\n"

private def ioE {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

/-- Capture an async computation's typed failure as a value, keeping only `IO.Error` in the outer channel. -/
private def capture {ε α : Type} (a : LeanIn.Task.EAsync ε α) :
    LeanIn.Task.EAsync IO.Error (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- Submit a spawn and keep its typed `SpawnError` as a value. -/
private def spawnC (file : String) (args : Array String := #[]) (cwd : String := "")
    (env : Option (Array (String × String)) := none) :
    LeanIn.Task.EAsync IO.Error
      (Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process) :=
  capture (LeanIn.Net.Process.spawn file args cwd env)

/-- Print one spawn result and return the process only when the launch produced one. A local refusal is
returned as `none`, so a caller that expected a process fails. -/
private def describeSpawn (route label : String)
    (r : Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process) :
    LeanIn.Task.EAsync IO.Error (Option LeanIn.Net.Process.Process) := do
  match r with
  | .ok p =>
      monadLift (say s!"process|spawn|route={route}|case={label}|result=ok|pid={LeanIn.Net.Process.pid p}")
      pure (some p)
  | .error (.spawnFailed status name) =>
      monadLift (say
        s!"process|spawn|route={route}|case={label}|result=spawnFailed|status={status}|name={name}")
      pure none
  | .error (.refused _) =>
      pure none

/-- Render one termination outcome as its own record. -/
private def terminationRecord (route label : String) (t : LeanIn.Net.Process.Termination) : String :=
  match t with
  | .exited status => s!"process|wait|route={route}|case={label}|result=exited|status={status}"
  | .signalled signal => s!"process|wait|route={route}|case={label}|result=signalled|signal={signal}"

/-- Write the whole buffer through the adapter, advancing by the count each completed write accepted, and return
the cumulative count accepted. A write that accepts nothing, reports more bytes than it was handed, or never
finishes is a failure rather than a silently truncated payload. -/
private def writeAllAux (stream : Stream) (conn : LeanIn.Runtime.Conn) (bytes : ByteArray)
    (off total : Nat) : Nat → LeanIn.Task.EAsync IO.Error Nat
  | 0 =>
      throw (.userError
        s!"processTest: the child stdin accepted no complete payload after {total} of {bytes.size} bytes")
  | fuel + 1 =>
      if off >= bytes.size then
        pure total
      else do
        let accepted ← stream.write conn (bytes.extract off bytes.size)
        if accepted == 0 then
          throw (.userError s!"processTest: the child stdin accepted no bytes at offset {off}")
        else if accepted > bytes.size - off then
          throw (.userError
            s!"processTest: the child stdin reported {accepted} accepted bytes for the remaining {bytes.size - off}")
        else
          writeAllAux stream conn bytes (off + accepted) (total + accepted) fuel

private def writeAll (stream : Stream) (conn : LeanIn.Runtime.Conn) (bytes : ByteArray) :
    LeanIn.Task.EAsync IO.Error Nat :=
  writeAllAux stream conn bytes 0 0 1024

/-- Read through the adapter until `total` bytes have arrived, capping each call at `cap`, and return every
chunk it returned in call order. An end of stream, an empty chunk, or a chunk beyond the requested cap before
the expected count is complete is a failure rather than a fabricated or truncated read. -/
private def readChunksAux (stream : Stream) (conn : LeanIn.Runtime.Conn) (cap total received : Nat)
    (chunks : Array ByteArray) : Nat → LeanIn.Task.EAsync IO.Error (Array ByteArray)
  | 0 =>
      throw (.userError s!"processTest: the child stream delivered only {received} of {total} bytes")
  | fuel + 1 =>
      if received >= total then
        pure chunks
      else do
        let want := min cap (total - received)
        match ← stream.read conn want.toUInt64 with
        | none =>
            throw (.userError
              s!"processTest: the child stream reached end of stream after {received} of {total} bytes")
        | some chunk =>
            if chunk.size == 0 then
              throw (.userError s!"processTest: the child stream returned an empty chunk")
            else if chunk.size > want then
              throw (.userError
                s!"processTest: the child stream returned {chunk.size} bytes for a {want}-byte request")
            else
              readChunksAux stream conn cap total (received + chunk.size) (chunks.push chunk) fuel

private def readChunks (stream : Stream) (conn : LeanIn.Runtime.Conn) (cap total : Nat) :
    LeanIn.Task.EAsync IO.Error (Array ByteArray) :=
  readChunksAux stream conn cap total 0 #[] 1024

/-- Read through the adapter until it reports end of stream, rejecting an empty chunk before it. -/
private def readUntilEofAux (stream : Stream) (conn : LeanIn.Runtime.Conn)
    (chunks : Array ByteArray) : Nat → LeanIn.Task.EAsync IO.Error (Array ByteArray)
  | 0 => throw (.userError "processTest: the child stream did not reach end of stream")
  | fuel + 1 => do
      match ← stream.read conn 4096 with
      | none => pure chunks
      | some chunk =>
          if chunk.size == 0 then
            throw (.userError "processTest: the child stream returned an empty chunk before end of stream")
          else
            readUntilEofAux stream conn (chunks.push chunk) fuel

private def readUntilEof (stream : Stream) (conn : LeanIn.Runtime.Conn) :
    LeanIn.Task.EAsync IO.Error (Array ByteArray) :=
  readUntilEofAux stream conn #[] 1024

private def concatChunks (chunks : Array ByteArray) : ByteArray :=
  chunks.toList.foldl (fun acc chunk => acc ++ chunk) ByteArray.empty

/-- Require a managed pipe end from a spawn that requested `none` for that channel. -/
private def requireConn (what : String) :
    Option LeanIn.Runtime.Conn → LeanIn.Task.EAsync IO.Error LeanIn.Runtime.Conn
  | some c => pure c
  | none => throw (.userError s!"processTest: the {what} pipe end was absent on a pipe-backed spawn")

private structure EnvObservation where
  key : String
  present : Bool
  value : String

private def parseEnvLine (line : String) : Option EnvObservation :=
  match line.splitOn "|" with
  | ["env", key, present, value] =>
      some { key := key, present := present == "1", value := value }
  | _ => none

private def parseEnvReport (text : String) : List EnvObservation :=
  (text.splitOn "\n").filterMap parseEnvLine

/-- Re-emit one child's environment observation under the scenario's route and case labels. A key the child did
not report is printed with a non-boolean `present` marker so the fixture's detector fails rather than binding
an absence. -/
private def emitEnv (route case : String) (reportText : String) (key : String) : IO Unit := do
  match (parseEnvReport reportText).find? (fun o => o.key == key) with
  | some o =>
      say s!"process|env|route={route}|case={case}|variable={key}|present={if o.present then 1 else 0}|value={o.value}"
  | none =>
      say s!"process|env|route={route}|case={case}|variable={key}|present=missing|value="

private def reportEnv (route case : String) (path key : String) : LeanIn.Task.EAsync IO.Error Unit := do
  let text ← ioE (IO.FS.readFile ⟨path⟩)
  ioE (emitEnv route case text key)

private def childEnvArgs (report : String) (keys : Array String) : Array String :=
  #["child", "env", report] ++ keys

/-! ## Child fixture modes -/

private def childExit (status : String) : IO UInt32 := do
  match status.toNat? with
  | some n => return n.toUInt32
  | none =>
      IO.eprintln s!"processTest child: invalid exit status [{status}]"
      return 2

/-- Open the named FIFO for reading and wait for its writer to close. The driver holds that writer through the
kill and reap; if the driver fails, process exit closes it and this read returns EOF instead of leaving the
child alive. No clock or sleep is involved. -/
private def childBlock (fifo : String) : IO UInt32 := do
  IO.FS.withFile ⟨fifo⟩ .read fun h => do
    let _ ← h.read 1
    pure ()
  return 0

private def childEcho : IO UInt32 := do
  let err ← IO.getStderr
  err.write stderrBanner.toUTF8
  err.flush
  let inp ← IO.getStdin
  let out ← IO.getStdout
  let mut go := true
  while go do
    let chunk ← inp.read stdioPayload.size.toUSize
    if chunk.isEmpty then
      go := false
    else
      out.write chunk
      out.flush
  return 0

/-- Read exactly `nbytes` from stdin, write them back to stdout, write the fixed banner on stderr, and exit 0. A
missing byte at end of stream or an unparsable count is a child setup failure. -/
private def childEcho3 (nText : String) : IO UInt32 := do
  match nText.toNat? with
  | none =>
      IO.eprintln s!"processTest child: invalid echo3 byte count [{nText}]"
      return 2
  | some n => do
      let inp ← IO.getStdin
      let out ← IO.getStdout
      let mut remaining := n
      let mut buf := ByteArray.empty
      while remaining > 0 do
        let chunk ← inp.read remaining.toUSize
        if chunk.isEmpty then
          IO.eprintln s!"processTest child: echo3 reached EOF with {remaining} bytes missing"
          return 2
        buf := buf ++ chunk
        remaining := remaining - chunk.size
      out.write buf
      out.flush
      let err ← IO.getStderr
      err.write stderrBanner.toUTF8
      err.flush
      return 0

private def childEnvReport (path : String) (keys : List String) : IO UInt32 := do
  let mut out := ""
  for key in keys do
    match ← IO.getEnv key with
    | some value => out := out ++ s!"env|{key}|1|{value}\n"
    | none       => out := out ++ s!"env|{key}|0|\n"
  IO.FS.writeFile ⟨path⟩ out
  return 0

/-! ## Driver helpers -/

private def finish (id : String) (r : Except ScenarioFailure Unit) : IO UInt32 :=
  match r with
  | .ok () => pure 0
  | .error (.setup text) => do
      IO.eprintln s!"processTest|{id}|error={text}"
      pure 2
  | .error (.scenario text) => do
      IO.eprintln s!"processTest|{id}|error={text}"
      pure 1

private def runCarrier {α : Type} (prog : LeanIn.Task.EAsync IO.Error α) :
    IO (Except ScenarioFailure α) := do
  try
    let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    match ← LeanIn.Runtime.run e prog with
    | .ok v => pure (.ok v)
    | .error err => pure (.error (.scenario (toString err)))
  catch err => pure (.error (.scenario (toString err)))

/-- Drive a computation with no registered carrier loop, so the process route selects the default libuv context
and this driver's own `driveOnce` pump serves it. -/
private def runDefault {α : Type} (prog : LeanIn.Task.EAsync IO.Error α) :
    IO (Except ScenarioFailure α) := do
  try
    let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    match ← LeanIn.Runtime.runWith e (pure 0) (LeanIn.Runtime.Io.driveOnce false) prog with
    | .ok v => pure (.ok v)
    | .error err => pure (.error (.scenario (toString err)))
  catch err => pure (.error (.scenario (toString err)))

private def runCarrierScenario (id : String) (prog : LeanIn.Task.EAsync IO.Error Unit) : IO UInt32 := do
  finish id (← runCarrier prog)

private def runDefaultScenario (id : String) (prog : LeanIn.Task.EAsync IO.Error Unit) : IO UInt32 := do
  finish id (← runDefault prog)

/-! ## Pinned-process driver helpers -/

/-- A one-shot completion latch, so the caller thread can wait for a lane's program without a clock. -/
private structure Latch where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Latch.new : IO Latch := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Latch.signal (l : Latch) : IO Unit :=
  l.state.atomically do
    set true
    l.cv.notifyAll

private def Latch.wait (l : Latch) : IO Unit :=
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

/-- Await a join cell in the fixture's typed channel. -/
private def awaitJoin {α : Type} (cell : LeanIn.Task.Join α) :
    LeanIn.Task.EAsync IO.Error α := do
  let token ← ioE LeanIn.Task.Cancel.new
  LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.await (show LeanIn.Task.Task α from ⟨cell, token⟩))

/-- Push a completion item onto a named worker's pinned lane. -/
private def lanePush {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat) :
    LeanIn.Task.Item → BaseIO Unit :=
  fun it => do
    let _ ← LeanIn.Sched.Executor.tryPushPinnedRaw e worker (LeanIn.Task.Item.sendable it).val
    pure ()

/-- Build and fire one step whose context carries the owner-stop capability, with the firing lane's own
pinned push as its route. -/
private def firedLane {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (cancel : LeanIn.Task.Cancel) (a : LeanIn.Task.Async α)
    (done : α → LeanIn.Task.Ctx → IO Unit) : Nat → IO Unit :=
  fun i => do
    let stopCap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e i)
    let ctx := LeanIn.Task.Ctx.at cancel
      (fun n it => lanePush e n it) (lanePush e i)
      (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it)
      (LeanIn.Sched.Executor.ownerToken e) {} i none (some stopCap)
      (LeanIn.Runtime.ownerIdentities e)
    a.step done ctx

/-- Push a typed computation onto a worker's pinned lane and await its completion on `resolvePush`. -/
private def laneRun {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (resolvePush : LeanIn.Task.Item → BaseIO Unit)
    (act : LeanIn.Task.EAsync IO.Error Unit) : LeanIn.Task.EAsync IO.Error Unit := do
  let cell ← ioE (LeanIn.Task.Join.new (α := Except IO.Error Unit))
  let cancel ← ioE LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel)
    (fun i => do
      try
        LeanIn.Runtime.fired cancel e act
          (fun v _ => LeanIn.Task.Join.resolveFirst cell resolvePush v) i
      catch err =>
        LeanIn.Task.Join.resolveFirst cell resolvePush (.error err))
  match ← monadLift
      (LeanIn.Sched.Executor.tryPushPinnedRaw e worker (LeanIn.Task.Item.sendable item).val) with
  | .accepted => pure ()
  | .refused => throw (IO.userError "processTest: the lane item was refused")
  let outcome ← awaitJoin cell
  match outcome with
  | .ok () => pure ()
  | .error err => throw err

/-- Read the calling step's firing lane index when it belongs to `e`. -/
private def currentLaneIndex {cap : Nat} (e : LeanIn.Runtime.Executor cap) :
    LeanIn.Task.Async (Option Nat) :=
  ⟨fun k ctx => do
    let lane := match ctx.currentOwnerLane? with
      | some (token, idx) =>
          if LeanIn.Sched.Executor.OwnerToken.same token
              (LeanIn.Sched.Executor.ownerToken e) then some idx else none
      | none => none
    k lane ctx⟩

private def currentLaneIndexE {cap : Nat} (e : LeanIn.Runtime.Executor cap) :
    LeanIn.Task.EAsync IO.Error (Option Nat) :=
  LeanIn.Task.EAsync.ofAsync (currentLaneIndex e)

/-- Render a pinned wait record with its continuation's firing lane and the lane that called `wait`. -/
private def pinnedWaitRecord (label : String) (t : LeanIn.Net.Process.Termination)
    (lane? waiter? : Option Nat) : String :=
  let laneText := match lane? with
    | some n => toString n
    | none => "-"
  let waiterText := match waiter? with
    | some n => toString n
    | none => "-"
  match t with
  | .exited status =>
      s!"process|wait|route=pinned|case={label}|result=exited|status={status}|lane={laneText}|waiter={waiterText}"
  | .signalled signal =>
      s!"process|wait|route=pinned|case={label}|result=signalled|signal={signal}|lane={laneText}|waiter={waiterText}"

/-- Open a blocking FIFO writer on a helper thread and wait until the child reader has opened its end. The
`.write` open pairs with the child's `.read` open, so its completion proves the child is reading before the
driver queues the release; the writer stays open until `release` is signalled. -/
private def startFifoWriter (fifo : String) (release : Latch) :
    IO (_root_.Task (Except IO.Error Unit)) := do
  let ready ← Latch.new
  let thread : _root_.Task (Except IO.Error Unit) ← IO.asTask (do
      try
        IO.FS.withFile ⟨fifo⟩ .write fun writer => do
          ready.signal
          release.wait
          let _ ← writer.flush
          pure ()
        pure ()
      catch err =>
        ready.signal
        throw err) _root_.Task.Priority.dedicated
  ready.wait
  pure thread

private def joinFifoWriter (thread : _root_.Task (Except IO.Error Unit)) : IO Unit := do
  match ← IO.wait thread with
  | .ok () => pure ()
  | .error err => throw err

/-- One driver-queued lane item's completion latch and any failure its computation recorded. -/
private structure LaneItemRun where
  done    : Latch
  failure : IO.Ref (Option String)

private def awaitLaneRun (run : LaneItemRun) : IO Unit := do
  run.done.wait
  match ← run.failure.get with
  | some msg => throw (IO.userError msg)
  | none => pure ()

/-- Build a lane item whose root runs on `worker` under the runtime's fired context and whose completion signals
the returned latch. -/
private def makeLaneItem {cap : Nat} (e : LeanIn.Runtime.Executor cap) (_worker : Nat)
    (act : LeanIn.Task.EAsync IO.Error Unit) : IO (LeanIn.Task.Item × LaneItemRun) := do
  let done ← Latch.new
  let failure ← IO.mkRef (none : Option String)
  let cancel ← LeanIn.Task.Cancel.new
  let wrapped : LeanIn.Task.EAsync IO.Error Unit := do
    try
      act
    catch err =>
      ioE (failure.set (some (toString err)))
  let item := LeanIn.Task.Item.ofIndexed (some cancel) (fun i => do
    let complete : IO Unit := done.signal
    try
      LeanIn.Runtime.fired cancel e wrapped (fun _ _ => complete) i
    catch err => do
      failure.set (some (toString err))
      complete)
  pure (item, ⟨done, failure⟩)

/-- Build a lane item with the fixture's lane-routed context, whose route table lands deferred continuations on
the pinned lane so a manually driven owner thread takes them. -/
private def makeOwnerLaneItem {cap : Nat} (e : LeanIn.Runtime.Executor cap) (_worker : Nat)
    (act : LeanIn.Task.EAsync IO.Error Unit) : IO (LeanIn.Task.Item × LaneItemRun) := do
  let done ← Latch.new
  let failure ← IO.mkRef (none : Option String)
  let cancel ← LeanIn.Task.Cancel.new
  let wrapped : LeanIn.Task.EAsync IO.Error Unit := do
    try
      act
    catch err =>
      ioE (failure.set (some (toString err)))
  let item := LeanIn.Task.Item.ofIndexed (some cancel) (fun i => do
    let complete : IO Unit := done.signal
    try
      firedLane e cancel wrapped (fun _ _ => complete) i
    catch err => do
      failure.set (some (toString err))
      complete)
  pure (item, ⟨done, failure⟩)

private def pushLaneAct {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (act : LeanIn.Task.EAsync IO.Error Unit) : IO LaneItemRun := do
  let (item, run) ← makeLaneItem e worker act
  match ← LeanIn.Sched.Executor.tryPushPinnedRaw e worker (LeanIn.Task.Item.sendable item).val with
  | .accepted => pure run
  | .refused => do
      run.failure.set (some "processTest: the lane item was refused")
      run.done.signal
      pure run
/-- Step `Process.spawnPinned` synchronously under `ctx`, returning its result only when the step settles
inline. -/
private def spawnPinnedInline (file : String) (args : Array String := #[]) (cwd : String := "")
    (env : Option (Array (String × String)) := none) (ctx : LeanIn.Task.Ctx) :
    IO (Option (Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process)) := do
  let out ← IO.mkRef (none : Option (Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process))
  (LeanIn.Net.Process.spawnPinned file args cwd env).step
    (fun r _ => out.set (some r)) ctx
  out.get

/-- The first decimal run in a string, used to read the pid a release refusal names from the refusal's own
message when no handle exists. -/
private def firstDecimalRun (s : String) : Option String :=
  let rec go (cs : List Char) (acc : String) (seen : Bool) : Option String :=
    match cs with
    | [] => if acc.isEmpty then none else some acc
    | c :: rest =>
        if '0' ≤ c ∧ c ≤ '9' then
          go rest (acc.push c) true
        else if seen && !acc.isEmpty then
          some acc
        else
          go rest "" false
  go s.toList "" false

/-- Emit a pinned spawn record with its pid and owner-lane field when the launch succeeded. -/
private def describePinnedSpawn (label : String) (lane? : Option Nat)
    (r : Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process) :
    LeanIn.Task.EAsync IO.Error (Option LeanIn.Net.Process.Process) := do
  match r with
  | .ok p =>
      let laneText := match lane? with
        | some n => toString n
        | none => "-"
      monadLift (say
        s!"process|spawn|route=pinned|case={label}|result=ok|pid={LeanIn.Net.Process.pid p}|lane={laneText}")
      pure (some p)
  | .error (.spawnFailed status name) =>
      monadLift (say
        s!"process|spawn|route=pinned|case={label}|result=spawnFailed|status={status}|name={name}")
      pure none
  | .error (.refused message) =>
      monadLift (say
        s!"process|spawn|route=pinned|case={label}|result=refused|message={sanitize message}")
      pure none

/-- Run a computation as the root of worker `0`'s pinned lane on a started-carrier executor and wait for the
program's own latch. -/
private def runCarrierProgram {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (prog : LeanIn.Task.EAsync IO.Error Unit) : IO (Except ScenarioFailure Unit) := do
  let done ← Latch.new
  let failure ← IO.mkRef (none : Option String)
  let guarded : LeanIn.Task.EAsync IO.Error Unit := do
    try
      prog
    catch err =>
      ioE (failure.set (some (toString err)))
    ioE done.signal
  try
    let _ ← LeanIn.Runtime.Spawn.spawnCallerLane e guarded
    done.wait
    match ← failure.get with
    | some msg => pure (.error (.scenario msg))
    | none => pure (.ok ())
  catch err => pure (.error (.scenario (toString err)))

/-- Start `count` carriers for `e`, run `body`, then stop and join the carriers. -/
private def withStartedCarriers {cap : Nat} (e : LeanIn.Runtime.Executor cap) (count : Nat)
    (body : IO (Except ScenarioFailure Unit)) : IO (Except ScenarioFailure Unit) := do
  let carriers ← LeanIn.Runtime.startCarriers e count
  let r ← try body catch err => pure (.error (.scenario (toString err)))
  let joinFailure? ← try
      LeanIn.Runtime.Carriers.stop carriers
      LeanIn.Runtime.Carriers.join carriers
      pure (none : Option String)
    catch err => pure (some (toString err))
  match r, joinFailure? with
  | .error f, _ => pure (.error f)
  | .ok (), some msg => pure (.error (.scenario msg))
  | .ok (), none => pure (.ok ())

private def killWaitProg (route label : String) (p : LeanIn.Net.Process.Process) :
    LeanIn.Task.EAsync IO.Error Unit := do
  LeanIn.Net.Process.kill p 9
  monadLift (say s!"process|kill|route={route}|case={label}|signal=9|result=ok")
  let t ← LeanIn.Net.Process.wait p
  monadLift (say (terminationRecord route label t))

private def spawnBlockProg (route self fifo : String) :
    LeanIn.Task.EAsync IO.Error LeanIn.Net.Process.Process := do
  let r ← spawnC self #["child", "block", fifo] "" none
  match ← describeSpawn route "live" r with
  | some p => pure p
  | none => throw (.userError "processTest: the live child was not spawned")

/-- Spawn one long-lived child, kill it, and emit its reaped termination record. The caller holds the FIFO writer
across this program, so the child cannot observe EOF before it is killed. -/
private def blockSignalProg (route label self fifo : String) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let r ← spawnC self #["child", "block", fifo] "" none
  match ← describeSpawn route label r with
  | none => throw (.userError "processTest: the block child was not spawned")
  | some p => do
      LeanIn.Net.Process.kill p 9
      monadLift (say s!"process|kill|route={route}|case={label}|signal=9|result=ok")
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord route label t))

/-- Run the block-signal program inside the FIFO writer's scope. The writer is opened before the child exists
and held across the spawn, kill, wait and terminating record, so the child cannot observe EOF before `wait`;
the scope ends -- flushing the writer and releasing it -- only after the record is complete. -/
private def withBlockWriter (route label self tmp : String)
    (run : LeanIn.Task.EAsync IO.Error Unit → IO (Except ScenarioFailure Unit)) :
    IO (Except ScenarioFailure Unit) := do
  try
    IO.FS.withFile ⟨tmp ++ "/block.fifo"⟩ .readWrite fun writer => do
      let r ← run (blockSignalProg route label self (tmp ++ "/block.fifo"))
      IO.FS.Handle.flush writer
      pure r
  catch err => pure (.error (.scenario (toString err)))

/-! ## Environment cases shared by C1 and C9 -/

private def invalidNulCheck (route : String) :
    List (String × String × Array String × String) →
    LeanIn.Task.EAsync IO.Error (Option String)
  | [] => pure none
  | (label, file, args, cwd) :: rest => do
      match ← spawnC file args cwd none with
      | .error (.refused _) => do
          monadLift (say s!"process|spawn|route={route}|case={label}|result=refused")
          invalidNulCheck route rest
      | .error (.spawnFailed status name) =>
          pure (some
            s!"processTest: {label} failed to spawn ({status}) for {name} instead of refusing locally")
      | .ok p => do
          let _ ← LeanIn.Net.Process.wait p
          pure (some s!"processTest: {label} produced a process")

private def envCases (route tmp self sentinel : String) :
    LeanIn.Task.EAsync IO.Error (Option String) := do
  -- The parent's own environment is the affirmative control for inheritance and for the absent inherited key
  -- in the replacement case: the same detector first reports the sentinel present here.
  match ← ioE (IO.getEnv sentinel) with
  | some value =>
      monadLift (say s!"process|env|route={route}|control=sentinel|present=1|value={value}")
  | none => throw (.userError "processTest: the parent sentinel could not be published")
  -- `env := none` inherits the parent environment.
  let noneReport := tmp ++ "/" ++ route ++ "-none.txt"
  let rNone ← spawnC self (childEnvArgs noneReport #[sentinel]) "" none
  match ← describeSpawn route "none" rNone with
  | none => throw (.userError "processTest: the inheritance child was not spawned")
  | some p => do
      let t ← LeanIn.Net.Process.wait p
      match t with
      | .exited 0 => reportEnv route "none" noneReport sentinel
      | _ => throw (.userError "processTest: the inheritance child did not exit 0")
  -- `env := some` supplies exactly the given pairs: the supplied key is present and the omitted inherited
  -- sentinel is absent.
  let someReport := tmp ++ "/" ++ route ++ "-some.txt"
  let someEnv : Option (Array (String × String)) :=
    some #[("LEANIN_PROC_SUPPLIED", "supplied-value")]
  let rSome ← spawnC self (childEnvArgs someReport #["LEANIN_PROC_SUPPLIED", sentinel]) "" someEnv
  match ← describeSpawn route "some" rSome with
  | none => throw (.userError "processTest: the replacement child was not spawned")
  | some p => do
      let t ← LeanIn.Net.Process.wait p
      match t with
      | .exited 0 => do
          reportEnv route "some" someReport "LEANIN_PROC_SUPPLIED"
          reportEnv route "some" someReport sentinel
      | _ => throw (.userError "processTest: the replacement child did not exit 0")
  -- A repeated supplied key resolves to its last value.
  let dupReport := tmp ++ "/" ++ route ++ "-dup.txt"
  let dupEnv : Option (Array (String × String)) :=
    some #[("LEANIN_PROC_DUP", "first"), ("LEANIN_PROC_DUP", "second")]
  let rDup ← spawnC self (childEnvArgs dupReport #["LEANIN_PROC_DUP"]) "" dupEnv
  match ← describeSpawn route "dup" rDup with
  | none => throw (.userError "processTest: the duplicate-key child was not spawned")
  | some p => do
      let t ← LeanIn.Net.Process.wait p
      match t with
      | .exited 0 => reportEnv route "dup" dupReport "LEANIN_PROC_DUP"
      | _ => throw (.userError "processTest: the duplicate-key child did not exit 0")
  -- Each invalid entry yields the typed local refusal, observed as a `result=refused` record that carries no
  -- pid; a spawn failure or a produced process for an invalid entry fails the driver.
  let nul := String.singleton (Char.ofNat 0)
  let invalid : List (String × Array (String × String)) := [
    ("invalid-nul-key", #[("BAD" ++ nul ++ "KEY", "value")]),
    ("invalid-nul-value", #[("GOOD", "val" ++ nul ++ "ue")]),
    ("invalid-equals-key", #[("BAD=KEY", "value")])]
  invalid.forM fun (label, pairs) => do
    match ← spawnC self #["child", "exit", "0"] "" (some pairs) with
    | .error (.refused _) =>
        monadLift (say s!"process|spawn|route={route}|case={label}|result=refused")
    | .error (.spawnFailed status name) =>
        throw (.userError
          s!"processTest: {label} failed to spawn ({status}) for {name} instead of refusing locally")
    | .ok p => do
        let _ ← LeanIn.Net.Process.wait p
        throw (.userError s!"processTest: {label} produced a process")
  -- A NUL in the executable file, in an argv element, or in the working directory is also refused locally
  -- with the same record shape. On the unfixed path the native string copy truncates at the NUL, so a
  -- produced child uses a deliberately short-lived `child exit 0` mode and is reaped before failing.
  let invalidNul : List (String × String × Array String × String) := [
    ("invalid-nul-file", self ++ nul ++ "ignored", #["child", "exit", "0"], ""),
    ("invalid-nul-argv", self, #["child", "exit", "0" ++ nul ++ "ignored"], ""),
    ("invalid-nul-cwd", self, #["child", "exit", "0"], tmp ++ nul ++ "ignored")]
  invalidNulCheck route invalidNul

/-! ## C1 — asynchronous launch and environment semantics on the carrier route -/

private def c1Program (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  match ← runCarrier (envCases "carrier" tmp self "LEANIN_PROC_SENTINEL") with
  | .error f => pure (.error f)
  | .ok (some msg) => pure (.error (.scenario msg))
  | .ok none =>
      -- Spawn completion is distinct from termination: the child is alive when the spawn record is printed, and
      -- only the later kill and wait report its signal.
      withBlockWriter "carrier" "async" self tmp runCarrier

/-! ## C2 — a failed spawn leaves the same context usable -/

private def c2Program (self : String) : LeanIn.Task.EAsync IO.Error Unit := do
  let missing := "/nonexistent/leanin-process-test-missing"
  let r0 ← spawnC missing #[] "" none
  match ← describeSpawn "carrier" "missing" r0 with
  | some p => do
      let _ ← LeanIn.Net.Process.wait p
      throw (.userError "processTest: spawning a missing executable produced a process")
  | none => pure ()
  let r1 ← spawnC self #["child", "exit", "0"] "" none
  match ← describeSpawn "carrier" "valid" r1 with
  | none => throw (.userError "processTest: the valid child was not spawned after the failed spawn")
  | some p => do
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord "carrier" "valid" t))

/-! ## C3 — a normal exit carries its status -/

private def c3Program (self : String) : LeanIn.Task.EAsync IO.Error Unit := do
  let r ← spawnC self #["child", "exit", "7"] "" none
  match ← describeSpawn "carrier" "exit" r with
  | none => throw (.userError "processTest: the exit child was not spawned")
  | some p => do
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord "carrier" "exit" t))

/-! ## C4 — a signalled child is distinct from a normal exit -/

private def c4Program (self tmp : String) : IO (Except ScenarioFailure Unit) :=
  withBlockWriter "carrier" "signal" self tmp runCarrier

/-! ## C5 — live-child release refusal, retained kill/wait, and a successful retry -/

private def c5CarrierBody (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  -- The scoped writer keeps the FIFO open across the whole sequence; 4.35 has no explicit handle close,
  -- so its descriptor is released when this callback returns.
  IO.FS.withFile ⟨fifo⟩ .readWrite fun _writer => do
    let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    let lp ← LeanIn.Runtime.Io.CarrierLoop.new
    lp.bootstrap
    LeanIn.Runtime.Io.registerCarrierLoop lp
    match ← LeanIn.Runtime.runOn lp e (spawnBlockProg "carrier" self fifo) with
    | .error err =>
        try lp.shutdownAndFree catch _err => pure ()
        pure (.error (.scenario (toString err)))
    | .ok p => do
        let pid := LeanIn.Net.Process.pid p
        let refusal? : Option IO.Error ←
          try
            lp.shutdownAndFree
            pure none
          catch err => pure (some err)
        match refusal? with
        | none =>
            pure (.error (.scenario "the carrier loop released while its child was live"))
        | some err => do
            let message := sanitize (toString err)
            say s!"process|release|route=carrier|attempt=1|result=refused|pid={pid}|message={message}"
            match ← LeanIn.Runtime.runOn lp e (killWaitProg "carrier" "live" p) with
            | .error err2 =>
                pure (.error (.scenario s!"kill/wait after the refusal failed: {err2}"))
            | .ok () => do
                try
                  lp.shutdownAndFree
                  say "process|release|route=carrier|attempt=2|result=ok"
                  pure (.ok ())
                catch err3 =>
                  pure (.error (.scenario s!"the retried release failed: {err3}"))

private def c5Carrier (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  try c5CarrierBody self tmp
  catch err => pure (.error (.scenario (toString err)))

private def c5Default (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  -- The scoped writer keeps the FIFO open across the whole sequence; 4.35 has no explicit handle close,
  -- so its descriptor is released when this callback returns.
  IO.FS.withFile ⟨fifo⟩ .readWrite fun _writer => do
    match ← runDefault (spawnBlockProg "default" self fifo) with
    | .error f => pure (.error f)
    | .ok p => do
        let pid := LeanIn.Net.Process.pid p
        let refusal? : Option IO.Error ←
          try
            LeanIn.Runtime.Io.stop
            pure none
          catch err => pure (some err)
        match refusal? with
        | none =>
            pure (.error (.scenario "the default context released while its child was live"))
        | some err => do
            let message := sanitize (toString err)
            say s!"process|release|route=default|attempt=1|result=refused|pid={pid}|message={message}"
            match ← runDefault (killWaitProg "default" "live" p) with
            | .error f => pure (.error f)
            | .ok () => do
                try
                  LeanIn.Runtime.Io.stop
                  say "process|release|route=default|attempt=2|result=ok"
                  pure (.ok ())
                catch err3 =>
                  pure (.error (.scenario s!"the retried release failed: {err3}"))

private def c5Program (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  match ← c5Carrier self tmp with
  | .error f => pure (.error f)
  | .ok () => c5Default self tmp

/-! ## C6 — three pipe-backed channels carry bytes in their intended directions -/

private def c6Program (self : String) : LeanIn.Task.EAsync IO.Error Unit := do
  let route := "carrier"
  let r ← spawnC self #["child", "echo"] "" none
  match ← describeSpawn route "roundtrip" r with
  | none => throw (.userError "processTest: the stdio child was not spawned")
  | some p => do
      let stdinC ← requireConn "stdin" (LeanIn.Net.Process.stdin p)
      let stdoutC ← requireConn "stdout" (LeanIn.Net.Process.stdout p)
      let stderrC ← requireConn "stderr" (LeanIn.Net.Process.stderr p)
      let stream := LeanIn.Net.Pipe.connectedStream
      let accepted ← writeAll stream stdinC stdioPayload
      monadLift (say
        s!"process|stdio|route={route}|case=roundtrip|op=write|channel=stdin|bytes={hexBytes stdioPayload}|accepted={accepted}")
      let outChunks ← readChunks stream stdoutC 8 stdioPayload.size
      let out := concatChunks outChunks
      monadLift (say
        s!"process|stdio|route={route}|case=roundtrip|op=bytes|channel=stdout|bytes={hexBytes out}")
      let errChunks ← readChunks stream stderrC 8 stderrBanner.toUTF8.size
      let errBytes := concatChunks errChunks
      monadLift (say
        s!"process|stdio|route={route}|case=roundtrip|op=bytes|channel=stderr|bytes={hexBytes errBytes}")
      stream.close stdinC
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord route "roundtrip" t))

/-! ## C7 — closing stdin delivers EOF, and child output closes as stream EOF -/

private def c7Program (self : String) : LeanIn.Task.EAsync IO.Error Unit := do
  let route := "carrier"
  let r ← spawnC self #["child", "echo"] "" none
  match ← describeSpawn route "eof" r with
  | none => throw (.userError "processTest: the stdio child was not spawned")
  | some p => do
      let stdinC ← requireConn "stdin" (LeanIn.Net.Process.stdin p)
      let stdoutC ← requireConn "stdout" (LeanIn.Net.Process.stdout p)
      let stderrC ← requireConn "stderr" (LeanIn.Net.Process.stderr p)
      let stream := LeanIn.Net.Pipe.connectedStream
      let accepted ← writeAll stream stdinC stdioPayload
      monadLift (say
        s!"process|stdio|route={route}|case=eof|op=write|channel=stdin|bytes={hexBytes stdioPayload}|accepted={accepted}")
      stream.close stdinC
      monadLift (say s!"process|stdio|route={route}|case=eof|op=close|channel=stdin|result=ok")
      let outChunks ← readUntilEof stream stdoutC
      let out := concatChunks outChunks
      monadLift (say s!"process|stdio|route={route}|case=eof|op=bytes|channel=stdout|bytes={hexBytes out}")
      monadLift (say
        s!"process|stdio|route={route}|case=eof|op=eof|channel=stdout|after={out.size}|chunks={outChunks.size}")
      let errChunks ← readUntilEof stream stderrC
      let errBytes := concatChunks errChunks
      monadLift (say s!"process|stdio|route={route}|case=eof|op=bytes|channel=stderr|bytes={hexBytes errBytes}")
      monadLift (say
        s!"process|stdio|route={route}|case=eof|op=eof|channel=stderr|after={errBytes.size}|chunks={errChunks.size}")
      stream.close stdoutC
      monadLift (say s!"process|stdio|route={route}|case=eof|op=close|channel=stdout|result=ok")
      stream.close stderrC
      monadLift (say s!"process|stdio|route={route}|case=eof|op=close|channel=stderr|result=ok")
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord route "eof" t))

/-! ## C8 — a spawn cancelled between the delivery claim and handle delivery still settles coherently -/

/-- A bare executor worker that takes only worker `worker`'s pinned lane and registers no carrier loop, so a
spawn step fired there selects the default libuv context. Used as the control thread for the spawn-delivery
window; the driver thread drives worker 0 and pumps the default context. -/
private partial def c8BareWorker {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (stop : IO.Ref Bool) : IO Unit := do
  let mut go := true
  while go do
    match ← LeanIn.Sched.Executor.takePinned e worker with
    | some it =>
        LeanIn.Sched.LaneProvenance.withLane
          (LeanIn.Sched.Executor.ownerInstanceId e) worker do
          it.fireWith worker
    | none =>
        if ← stop.get then
          go := false
        else if ← LeanIn.Sched.Executor.isStopping e then
          go := false
        else do
          let _ ← LeanIn.Sched.Executor.park e worker

/-- Drive the C8 window and control phases on worker `0` with the default context pumped by `driveOnce`. -/
private def c8Driver {cap : Nat} (e : LeanIn.Runtime.Executor cap) (self fifo : String) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let route := "default"
  -- A gate left armed by an earlier failed run must not park the control phase.
  ioE LeanIn.Runtime.Io.clearSpawnDeliveryGate
  ioE LeanIn.Runtime.Io.stageSpawnDeliveryGate
  monadLift (say "process|gate|route=default|case=window|staged=1")
  let outcomeCell ← ioE (LeanIn.Task.Join.new
    (α := Except IO.Error (Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process)))
  let spawnCancel ← ioE LeanIn.Task.Cancel.new
  let spawnAct := spawnC self #["child", "block", fifo] "" none
  let spawnItem := LeanIn.Task.Item.ofIndexed (some spawnCancel) fun i => do
    let ctx := LeanIn.Task.Ctx.at spawnCancel
      (fun n it => lanePush e n it)
      (lanePush e 1)
      (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it)
      (LeanIn.Sched.Executor.ownerToken e) {} i none none
      (LeanIn.Runtime.ownerIdentities e)
    try
      spawnAct.step (fun r _ =>
        LeanIn.Task.settleCompleted ⟨outcomeCell, spawnCancel⟩
          (LeanIn.Runtime.sharedPush e) r) ctx
    catch err =>
      let failure : Except IO.Error
          (Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process) :=
        .error err
      LeanIn.Task.settleCompleted ⟨outcomeCell, spawnCancel⟩
        (LeanIn.Runtime.sharedPush e) failure
  match ← monadLift (LeanIn.Sched.Executor.tryPushPinnedRaw e 1
      (LeanIn.Task.Item.sendable spawnItem).val) with
  | .accepted => pure ()
  | .refused => throw (.userError "processTest: worker 1 refused the window spawn item")
  -- Bounded setup poll: pump the default context and let the worker thread consume the parked completion.
  let mut reached ← ioE LeanIn.Runtime.Io.spawnDeliveryGateReached
  let mut turns : Nat := 0
  while !reached && turns < 20 do
    turns := turns + 1
    let _ ← ioE (LeanIn.Runtime.Io.driveOnce false)
    let mut inner : Nat := 0
    while !reached && inner < 50 do
      inner := inner + 1
      reached ← ioE LeanIn.Runtime.Io.spawnDeliveryGateReached
      if !reached then
        ioE (IO.sleep 1)
  unless reached do
    throw (.userError "processTest setup: the spawn delivery gate was not reached within its bound")
  monadLift (say "process|gate|route=default|case=window|reached=1")
  let writerRelease ← ioE Latch.new
  let writer ← ioE (startFifoWriter fifo writerRelease)
  let markerText := "processTest: the window spawn task was cancelled before handle delivery"
  let outcomeTask : LeanIn.Task.Task
      (Except IO.Error (Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process)) :=
    ⟨outcomeCell, spawnCancel⟩
  monadLift (LeanIn.Task.Task.cancel outcomeTask
    (LeanIn.Runtime.sharedPush e) (.error (IO.Error.userError markerText)))
  monadLift (say "process|cancel|route=default|case=window|result=submitted")
  ioE LeanIn.Runtime.Io.releaseSpawnDeliveryGate
  monadLift (say "process|gate|route=default|case=window|released=1")
  let outcome ← awaitJoin outcomeCell
  match outcome with
  | .ok (.ok p) => do
      let pid := LeanIn.Net.Process.pid p
      monadLift (say s!"process|spawn|route={route}|case=window|result=ok|pid={pid}")
      let _ ← LeanIn.Net.Process.kill p 9
      monadLift (say s!"process|kill|route={route}|case=window|signal=9|result=ok")
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord route "window" t))
      let mut attempt := 0
      let mut released := false
      let mut lastError := ""
      while !released && attempt < 64 do
        attempt := attempt + 1
        let r : Except IO.Error Unit ← ioE (try
          LeanIn.Runtime.Io.stop
          pure (.ok ())
        catch err => pure (.error err))
        match r with
        | .ok () => released := true
        | .error err => lastError := toString err
      unless released do
        throw (.userError
          s!"processTest: the default context did not release within 64 attempts: {lastError}")
      monadLift (say s!"process|release|route={route}|case=window|attempt={attempt}|result=ok")
      ioE writerRelease.signal
      ioE (joinFifoWriter writer)
      -- Control phase: with the gate unstaged the same parser finds the same four record kinds.
      ioE LeanIn.Runtime.Io.clearSpawnDeliveryGate
      let controlReached ← ioE LeanIn.Runtime.Io.spawnDeliveryGateReached
      if controlReached then
        throw (.userError "processTest: the unstaged spawn delivery gate reported reached")
      let control ← spawnC self #["child", "block", fifo] "" none
      let controlProcess ← match control with
        | .ok cp => pure cp
        | .error (.spawnFailed status name) => do
            monadLift (say
              s!"process|spawn|route={route}|case=control|result=spawnFailed|status={status}|name={name}")
            throw (.userError "processTest: the control child failed to spawn")
        | .error (.refused message) => do
            monadLift (say
              s!"process|spawn|route={route}|case=control|result=refused|message={sanitize message}")
            throw (.userError "processTest: the control child was refused")
      monadLift (say
        s!"process|spawn|route={route}|case=control|result=ok|pid={LeanIn.Net.Process.pid controlProcess}")
      let controlRelease ← ioE Latch.new
      let controlWriter ← ioE (startFifoWriter fifo controlRelease)
      let _ ← LeanIn.Net.Process.kill controlProcess 9
      monadLift (say s!"process|kill|route={route}|case=control|signal=9|result=ok")
      let controlTerm ← LeanIn.Net.Process.wait controlProcess
      monadLift (say (terminationRecord route "control" controlTerm))
      let mut controlAttempt := 0
      let mut controlReleased := false
      let mut controlLast := ""
      while !controlReleased && controlAttempt < 64 do
        controlAttempt := controlAttempt + 1
        let r : Except IO.Error Unit ← ioE (try
          LeanIn.Runtime.Io.stop
          pure (.ok ())
        catch err => pure (.error err))
        match r with
        | .ok () => controlReleased := true
        | .error err => controlLast := toString err
      unless controlReleased do
        throw (.userError
          s!"processTest: the control release did not succeed within 64 attempts: {controlLast}")
      monadLift (say
        s!"process|release|route={route}|case=control|attempt={controlAttempt}|result=ok")
      let controlReachedAfter ← ioE LeanIn.Runtime.Io.spawnDeliveryGateReached
      if controlReachedAfter then
        throw (.userError "processTest: the unstaged spawn delivery gate fired during the control phase")
      ioE (IO.eprintln "processTest|c8|note=control-gate-reached=false")
      ioE controlRelease.signal
      ioE (joinFifoWriter controlWriter)
  | .ok (.error (.spawnFailed status name)) => do
      monadLift (say
        s!"process|spawn|route={route}|case=window|result=spawnFailed|status={status}|name={name}")
      ioE writerRelease.signal
      ioE (joinFifoWriter writer)
      throw (.userError "processTest: the window child failed to spawn")
  | .ok (.error (.refused message)) => do
      monadLift (say
        s!"process|spawn|route={route}|case=window|result=refused|message={sanitize message}")
      ioE writerRelease.signal
      ioE (joinFifoWriter writer)
      throw (.userError "processTest: the window child was refused")
  | .error err => do
      unless toString err == markerText do
        throw (.userError s!"processTest: the window spawn failed with an unexpected error: {err}")
      monadLift (say s!"process|spawn|route={route}|case=window|result=cancelled")
      let refusal? : Option IO.Error ← ioE (try
        LeanIn.Runtime.Io.stop
        pure none
      catch e => pure (some e))
      match refusal? with
      | none =>
          monadLift (say s!"process|release|route={route}|case=window|attempt=1|result=ok")
      | some e => do
          let raw := toString e
          let message := sanitize raw
          let pid := match firstDecimalRun raw with
            | some digits => digits
            | none => "-"
          monadLift (say
            s!"process|release|route={route}|case=window|attempt=1|result=refused|pid={pid}|message={message}")
      ioE writerRelease.signal
      ioE (joinFifoWriter writer)
      -- The FIFO release lets the cancelled child exit on EOF; reap it and release the default context so the
      -- driver exits with the recorded cancellation outcome. This teardown emits no further records.
      let mut teardownAttempt := 0
      let mut tornDown := false
      while !tornDown && teardownAttempt < 64 do
        teardownAttempt := teardownAttempt + 1
        let _ ← ioE (LeanIn.Runtime.Io.driveOnce false)
        let r : Except IO.Error Unit ← ioE (try
          LeanIn.Runtime.Io.stop
          pure (.ok ())
        catch err => pure (.error err))
        match r with
        | .ok () => tornDown := true
        | .error _ => ioE (IO.sleep 1)
      unless tornDown do
        throw (.userError
          "processTest setup: the cancelled child was not reaped for the default-context teardown")

/-- Run the C8 window and control phases against the default context and a bare worker thread. -/
private def c8Program (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  try
    let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
    let stop ← IO.mkRef false
    let workerThread ← IO.asTask (c8BareWorker e 1 stop) _root_.Task.Priority.dedicated
    let result : Except IO.Error Unit ← try
        LeanIn.Runtime.runWith e (pure 0) (LeanIn.Runtime.Io.driveOnce false)
          (c8Driver e self fifo)
      catch err => pure (.error err)
    stop.set true
    let dummy := LeanIn.Task.Item.ofAction (pure ())
    let _ ← LeanIn.Sched.Executor.tryPushPinnedRaw e 1
      (LeanIn.Task.Item.sendable dummy).val
    let workerOutcome ← IO.wait workerThread
    let mapError (err : IO.Error) : ScenarioFailure :=
      let text := toString err
      if text.startsWith "processTest setup:" then .setup text else .scenario text
    match result with
    | .error err => pure (.error (mapError err))
    | .ok () =>
        match workerOutcome with
        | .error err =>
            pure (.error (.scenario s!"the c8 worker thread failed: {err}"))
        | .ok () => pure (.ok ())
  catch err => pure (.error (.scenario (toString err)))

/-! ## C9 — the default context preserves the carrier route's outcomes -/

private def c9RouteProgram (self tmp : String) :
    LeanIn.Task.EAsync IO.Error (Option String) := do
  let route := "default"
  match ← envCases route tmp self "LEANIN_PROC_SENTINEL" with
  | some msg => return some msg
  | none => pure ()
  let missing := "/nonexistent/leanin-process-test-missing"
  let r0 ← spawnC missing #[] "" none
  match ← describeSpawn route "missing" r0 with
  | some p => do
      let _ ← LeanIn.Net.Process.wait p
      throw (.userError "processTest: spawning a missing executable produced a process")
  | none => pure ()
  let r1 ← spawnC self #["child", "exit", "0"] "" none
  match ← describeSpawn route "valid" r1 with
  | none => throw (.userError "processTest: the valid child was not spawned after the failed spawn")
  | some p => do
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord route "valid" t))
  let r2 ← spawnC self #["child", "exit", "5"] "" none
  match ← describeSpawn route "exit" r2 with
  | none => throw (.userError "processTest: the exit child was not spawned")
  | some p => do
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord route "exit" t))
  pure none

private def c9Program (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  match ← runDefault (c9RouteProgram self tmp) with
  | .error f => pure (.error f)
  | .ok (some msg) => do
      try LeanIn.Runtime.Io.stop catch _err => pure ()
      pure (.error (.scenario msg))
  | .ok none => do
      match ← withBlockWriter "default" "signal" self tmp runDefault with
      | .ok () => do
          try LeanIn.Runtime.Io.stop catch _err => pure ()
          pure (.ok ())
      | .error f => pure (.error f)

/-! ## PP1 — born-pinned spawn surface -/

private def p1OwnerProgram {cap : Nat} (e : LeanIn.Runtime.Executor cap) (self : String) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let r ← capture (LeanIn.Net.Process.spawnPinned self #["child", "echo"] "" none)
  let lane? ← currentLaneIndexE e
  match ← describePinnedSpawn "owner" lane? r with
  | none => throw (IO.userError "processTest: the pinned echo child was not spawned")
  | some p => do
      let stdinC ← requireConn "stdin" (LeanIn.Net.Process.stdin p)
      let stdoutC ← requireConn "stdout" (LeanIn.Net.Process.stdout p)
      let stderrC ← requireConn "stderr" (LeanIn.Net.Process.stderr p)
      let stream := LeanIn.Net.Pipe.connectedStream
      let accepted ← writeAll stream stdinC stdioPayload
      monadLift (say
        s!"process|stdio|route=pinned|case=owner-roundtrip|op=write|channel=stdin|bytes={hexBytes stdioPayload}|accepted={accepted}")
      let outChunks ← readChunks stream stdoutC 8 stdioPayload.size
      let out := concatChunks outChunks
      monadLift (say
        s!"process|stdio|route=pinned|case=owner-roundtrip|op=bytes|channel=stdout|bytes={hexBytes out}")
      let errChunks ← readChunks stream stderrC 8 stderrBanner.toUTF8.size
      let errBytes := concatChunks errChunks
      monadLift (say
        s!"process|stdio|route=pinned|case=owner-roundtrip|op=bytes|channel=stderr|bytes={hexBytes errBytes}")
      stream.close stdinC
      monadLift (say
        "process|stdio|route=pinned|case=owner-roundtrip|op=close|channel=stdin|result=ok")
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord "pinned" "owner" t))

private def p1NoCapabilityItem {cap : Nat} (e : LeanIn.Runtime.Executor cap) (self : String)
    (latch : Latch) (failure : IO.Ref (Option String)) : IO LeanIn.Task.Item := do
  let cancel ← LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel) (fun i => do
    try
      let push := LeanIn.Runtime.sharedPush e
      let ctx := LeanIn.Task.Ctx.at cancel (fun _ it => push it) push
        (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it)
        (LeanIn.Sched.Executor.ownerToken e) {} i none none
        (LeanIn.Runtime.ownerIdentities e)
      match ← spawnPinnedInline self #["child", "exit", "0"] "" none ctx with
      | some (.error (.refused message)) =>
          say s!"process|spawn|route=pinned|case=no-capability|result=refused|message={sanitize message}"
      | some (.error (.spawnFailed status name)) =>
          throw (IO.userError
            s!"processTest: the no-capability attempt failed to spawn ({status}) for {name}")
      | some (.ok _) =>
          throw (IO.userError "processTest: the no-capability attempt produced a process")
      | none =>
          throw (IO.userError "processTest: the no-capability attempt did not refuse inline")
    catch err =>
      failure.set (some (toString err))
    latch.signal)
  pure item

private def p1NoCarrierLoop {cap : Nat} (e : LeanIn.Runtime.Executor cap) (self : String) : IO Unit := do
  let cancel ← LeanIn.Task.Cancel.new
  let stopCap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 1)
  let push := LeanIn.Runtime.sharedPush e
  let ctx := LeanIn.Task.Ctx.at cancel (fun _ it => push it) push
    (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it)
    (LeanIn.Sched.Executor.ownerToken e) {} 1 none (some stopCap)
    (LeanIn.Runtime.ownerIdentities e)
  let result ← LeanIn.Sched.LaneProvenance.withLane
      (LeanIn.Sched.Executor.ownerInstanceId e) 1 do
    spawnPinnedInline self #["child", "exit", "0"] "" none ctx
  match result with
  | some (.error (.refused message)) =>
      say s!"process|spawn|route=pinned|case=no-carrier-loop|result=refused|message={sanitize message}"
  | some (.error (.spawnFailed status name)) =>
      throw (IO.userError
        s!"processTest: the no-carrier-loop attempt failed to spawn ({status}) for {name}")
  | some (.ok _) =>
      throw (IO.userError "processTest: the no-carrier-loop attempt produced a process")
  | none =>
      throw (IO.userError "processTest: the no-carrier-loop attempt did not refuse inline")

private def p1NulProgram (self : String) : LeanIn.Task.EAsync IO.Error Unit := do
  let nul := String.singleton (Char.ofNat 0)
  let r ← capture (LeanIn.Net.Process.spawnPinned (self ++ nul ++ "ignored") #[] "" none)
  match r with
  | .error (.refused message) =>
      monadLift (say
        s!"process|spawn|route=pinned|case=nul-file|result=refused|message={sanitize message}")
  | .error (.spawnFailed status name) =>
      throw (IO.userError
        s!"processTest: the NUL-file attempt failed to spawn ({status}) for {name}")
  | .ok p => do
      let _ ← LeanIn.Net.Process.kill p 9
      let _ ← LeanIn.Net.Process.wait p
      throw (IO.userError "processTest: the NUL-file attempt produced a process")

private def emitPumpObservation (label : String) (tid? : Option Nat) : IO Unit := do
  let (present, tidText) := match tid? with
    | some tid => ("1", toString tid)
    | none => ("0", "none")
  say s!"process|pump|case={label}|present={present}|tid={tidText}"

private def waitPumpSome : Nat → IO (Option Nat)
  | 0 => LeanIn.Runtime.Io.pumpTid?
  | n + 1 => do
      match ← LeanIn.Runtime.Io.pumpTid? with
      | some tid => pure (some tid)
      | none => waitPumpSome n

private def p1PumpControlProgram (self : String) : LeanIn.Task.EAsync IO.Error Unit := do
  let r ← spawnC self #["child", "exit", "0"] "" none
  match ← describeSpawn "default" "pump-control" r with
  | none => throw (IO.userError "processTest: the pump-control child was not spawned")
  | some p => do
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord "default" "pump-control" t))

private def p1Program {cap : Nat} (e : LeanIn.Runtime.Executor cap) (self : String) :
    IO (Except ScenarioFailure Unit) := do
  match ← runCarrierProgram e (p1OwnerProgram e self) with
  | .error f => pure (.error f)
  | .ok () => do
      let latch ← Latch.new
      let failure ← IO.mkRef (none : Option String)
      let item ← p1NoCapabilityItem e self latch failure
      let pushed ← try
          match ← LeanIn.Sched.Executor.tryPushInjectRaw e
              (LeanIn.Task.Item.sendable item).val with
          | .accepted => pure true
          | .refused => pure false
        catch _ => pure false
      if !pushed then
        pure (.error (.scenario "processTest: the no-capability item was refused"))
      else do
        latch.wait
        match ← failure.get with
        | some msg => pure (.error (.scenario msg))
        | none => do
            try
              p1NoCarrierLoop e self
              let tidBefore ← LeanIn.Runtime.Io.pumpTid?
              emitPumpObservation "no-carrier-loop" tidBefore
              match tidBefore with
              | some _ =>
                  try LeanIn.Runtime.Io.stop catch _ => pure ()
                  pure (.error (.scenario
                    "processTest: the no-carrier-loop refusal started a default pump"))
              | none => do
                  match ← runDefault (p1PumpControlProgram self) with
                  | .error f => do
                      try LeanIn.Runtime.Io.stop catch _ => pure ()
                      pure (.error f)
                  | .ok () => do
                      let tidAfter ← waitPumpSome 1000000
                      emitPumpObservation "pump-control" tidAfter
                      try LeanIn.Runtime.Io.stop catch _ => pure ()
                      match tidAfter with
                      | none =>
                          pure (.error (.scenario
                            "processTest: the default-route spawn did not publish a pump thread"))
                      | some _ => do
                          match ← runCarrierProgram e (p1NulProgram self) with
                          | .error f => pure (.error f)
                          | .ok () => pure (.ok ())
            catch err => pure (.error (.scenario (toString err)))

private def p1Mode (self : String) : IO (Except ScenarioFailure Unit) := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  withStartedCarriers e 2 (p1Program e self)

/-! ## PP1B — off-owner owner gating on a born-pinned stdio end -/

private def p1bOwnerProgram {cap : Nat} (e : LeanIn.Runtime.Executor cap) (self : String) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let r ← capture (LeanIn.Net.Process.spawnPinned self #["child", "echo"] "" none)
  let lane? ← currentLaneIndexE e
  match ← describePinnedSpawn "owner" lane? r with
  | none => throw (IO.userError "processTest: the pinned echo child was not spawned")
  | some p => do
      let stdinC ← requireConn "stdin" (LeanIn.Net.Process.stdin p)
      let offAct : LeanIn.Task.EAsync IO.Error Unit := do
        let stream := LeanIn.Net.Pipe.connectedStream
        let accepted? : Option Nat ←
          try
            let accepted ← stream.write stdinC stdioPayload
            pure (some accepted)
          catch err =>
            monadLift (say
              s!"process|stdio|route=pinned|case=off-owner-send|op=write|channel=stdin|result=refused|message={sanitize (toString err)}")
            pure none
        match accepted? with
        | some _ => throw (IO.userError "processTest: the off-owner send was accepted")
        | none => pure ()
      laneRun e 1 (lanePush e 0) offAct
      let stream := LeanIn.Net.Pipe.connectedStream
      let accepted ← writeAll stream stdinC stdioPayload
      monadLift (say
        s!"process|stdio|route=pinned|case=owner-send|op=write|channel=stdin|bytes={hexBytes stdioPayload}|accepted={accepted}")
      stream.close stdinC
      monadLift (say
        "process|stdio|route=pinned|case=owner-send|op=close|channel=stdin|result=ok")
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord "pinned" "owner" t))

private def p1bMode (self : String) : IO (Except ScenarioFailure Unit) := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  withStartedCarriers e 2 (runCarrierProgram e (p1bOwnerProgram e self))

/-! ## PP1C — wait's termination wake lands on the owner lane -/

private def p1cMode (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  try
    let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
    withStartedCarriers e 2 (do
      try
        -- Phase 1: the owner lane spawns the child, holds its FIFO writer, queues the release behind itself
        -- on its own lane, and parks on wait, so the release runs strictly after the registration.
        let release1 ← Latch.new
        let release1Item := LeanIn.Task.Item.ofAction release1.signal
        let writer1Ref ← IO.mkRef (none : Option (_root_.Task (Except IO.Error Unit)))
        let phase1Act : LeanIn.Task.EAsync IO.Error Unit := do
          let r ← capture (LeanIn.Net.Process.spawnPinned self #["child", "block", fifo] "" none)
          let lane? ← currentLaneIndexE e
          match ← describePinnedSpawn "owner-lane" lane? r with
          | none => throw (IO.userError "processTest: the pinned block child was not spawned")
          | some p => do
              let waiter? ← currentLaneIndexE e
              let writer1 ← ioE (startFifoWriter fifo release1)
              ioE (writer1Ref.set (some writer1))
              monadLift (lanePush e 0 release1Item)
              let t ← LeanIn.Net.Process.wait p
              let laneAfter? ← currentLaneIndexE e
              monadLift (say (pinnedWaitRecord "owner-lane" t laneAfter? waiter?))
        let run1 ← pushLaneAct e 0 phase1Act
        awaitLaneRun run1
        match ← writer1Ref.get with
        | some writer1 => joinFifoWriter writer1
        | none => throw (IO.userError "processTest: phase 1 did not start its FIFO writer")
        -- Phase 2: the waiter fires on worker 1 while the child's owner lane is worker 0. The probe queued
        -- behind W on worker 1 runs only after W parked, gating the owner-lane launch; a second probe queued
        -- behind W's handle delivery gates the FIFO release after W's wait registration.
        let release2 ← Latch.new
        let writer2Ref ← IO.mkRef (none : Option (_root_.Task (Except IO.Error Unit)))
        let handleCell ← LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Net.Process.Process)
        let launchGate ← Latch.new
        let releaseGate ← LeanIn.Task.Join.new (α := Unit)
        let wAct : LeanIn.Task.EAsync IO.Error Unit := do
          let outcome ← awaitJoin handleCell
          match outcome with
          | .error err => throw err
          | .ok p => do
              let waiter? ← currentLaneIndexE e
              let t ← LeanIn.Net.Process.wait p
              let laneAfter? ← currentLaneIndexE e
              monadLift (say (pinnedWaitRecord "off-owner-waiter" t laneAfter? waiter?))
        let (itemW, runW) ← makeLaneItem e 1 wAct
        let probe1Item := LeanIn.Task.Item.ofAction launchGate.signal
        let probe2Item := LeanIn.Task.Item.ofAction
          (LeanIn.Task.Join.resolve releaseGate (lanePush e 0) ())
        let dAct : LeanIn.Task.EAsync IO.Error Unit := do
          let _ ← awaitJoin releaseGate
          ioE release2.signal
        let (itemD, runD) ← makeLaneItem e 0 dAct
        let cAct : LeanIn.Task.EAsync IO.Error Unit := do
          let r ← capture (LeanIn.Net.Process.spawnPinned self #["child", "block", fifo] "" none)
          let lane? ← currentLaneIndexE e
          match ← describePinnedSpawn "off-owner-waiter" lane? r with
          | none => do
              ioE (LeanIn.Task.Join.resolve handleCell (lanePush e 1)
                (.error (.userError "processTest: the pinned block child was not spawned")))
              throw (IO.userError "processTest: the pinned block child was not spawned")
          | some p => do
              let writer2 ← ioE (startFifoWriter fifo release2)
              ioE (writer2Ref.set (some writer2))
              ioE (LeanIn.Task.Join.resolve handleCell (lanePush e 1) (.ok p))
              monadLift (lanePush e 1 probe2Item)
              monadLift (lanePush e 0 itemD)
              let _ ← LeanIn.Net.Process.wait p
              pure ()
        let (itemC, runC) ← makeLaneItem e 0 cAct
        lanePush e 1 itemW
        lanePush e 1 probe1Item
        launchGate.wait
        lanePush e 0 itemC
        awaitLaneRun runW
        awaitLaneRun runC
        awaitLaneRun runD
        match ← writer2Ref.get with
        | some writer2 => joinFifoWriter writer2
        | none => throw (IO.userError "processTest: phase 2 did not start its FIFO writer")
        -- Phase 3: the unpinned carrier-route control.
        let controlAct : LeanIn.Task.EAsync IO.Error Unit := do
          let rc ← spawnC self #["child", "exit", "5"] "" none
          match ← describeSpawn "carrier" "unpinned-control" rc with
          | none => throw (IO.userError "processTest: the unpinned control child was not spawned")
          | some pc => do
              let tc ← LeanIn.Net.Process.wait pc
              monadLift (say (terminationRecord "carrier" "unpinned-control" tc))
        let controlRun ← pushLaneAct e 0 controlAct
        awaitLaneRun controlRun
        pure (.ok ())
      catch err => pure (.error (.scenario (toString err))))
  catch err => pure (.error (.scenario (toString err)))

/-! ## PP2 — cancel before the delivery claim leaves a cleanup-only child -/

private def p2Program (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  try
    IO.FS.withFile ⟨fifo⟩ .readWrite fun _writer => do
      let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
      let cancelA ← LeanIn.Task.Cancel.new
      let cellA ← LeanIn.Task.Join.new (α := Unit)
      let lpRef ← IO.mkRef (none : Option LeanIn.Runtime.Io.CarrierLoop)
      let aFailure ← IO.mkRef (none : Option String)
      let cFailure ← IO.mkRef (none : Option String)
      let itemC := LeanIn.Task.Item.ofAction do
        match ← lpRef.get with
        | none =>
            cFailure.set (some "processTest: the carrier loop was not published before the release attempt")
        | some lp => do
            let failed? : Option IO.Error ←
              try
                lp.shutdownAndFree
                pure none
              catch err => pure (some err)
            match failed? with
            | none =>
                cFailure.set (some
                  "processTest: the release succeeded before the cleanup-only child was reaped")
            | some err => do
                let raw := toString err
                let message := sanitize raw
                let pid := match firstDecimalRun raw with
                  | some digits => digits
                  | none => "-"
                say s!"process|release|route=pinned|case=cancel|attempt=1|result=refused|pid={pid}|message={message}"
      let itemB := LeanIn.Task.Item.ofAction do
        LeanIn.Task.Task.cancel ⟨cellA, cancelA⟩ (LeanIn.Runtime.sharedPush e) ()
        say "process|spawn|route=pinned|case=cancel|result=submitted"
        match ← lpRef.get with
        | none =>
            throw (IO.userError "processTest: the carrier loop was not published before cancellation")
        | some lp => do
            let _ ← LeanIn.Runtime.Io.CarrierLoop.driveOnce lp true
            pure ()
        match ← LeanIn.Sched.Executor.tryPushPinnedRaw e 0
            (LeanIn.Task.Item.sendable itemC).val with
        | .accepted => pure ()
        | .refused => throw (IO.userError "processTest: item C was refused")
      let aProg : LeanIn.Task.EAsync IO.Error Unit := do
        let lp ← ioE LeanIn.Runtime.Io.CarrierLoop.new
        ioE lp.bootstrap
        ioE (LeanIn.Runtime.Io.registerCarrierLoop lp)
        ioE (lpRef.set (some lp))
        match ← monadLift (LeanIn.Sched.Executor.tryPushPinnedRaw e 0
            (LeanIn.Task.Item.sendable itemB).val) with
        | .accepted => pure ()
        | .refused => throw (IO.userError "processTest: item B was refused")
        let r ← capture (LeanIn.Net.Process.spawnPinned self #["child", "block", fifo] "" none)
        match r with
        | .ok p => do
            let _ ← LeanIn.Net.Process.kill p 9
            let _ ← LeanIn.Net.Process.wait p
            throw (IO.userError "processTest: the cancelled launch produced a process")
        | .error (.refused message) =>
            throw (IO.userError s!"processTest: the pinned launch was refused: {message}")
        | .error (.spawnFailed status name) =>
            throw (IO.userError
              s!"processTest: the pinned launch failed to spawn ({status}) for {name}")
      let itemA := LeanIn.Task.Item.ofIndexed (some cancelA)
        (fun i => LeanIn.Runtime.fired cancelA e aProg
          (fun v _ => do
            match v with
            | .ok () => aFailure.set (some "processTest: the cancelled launch completed normally")
            | .error err => aFailure.set (some (toString err))) i)
      let result : Except ScenarioFailure Unit ←
        try
          LeanIn.Sched.LaneProvenance.withLane (LeanIn.Sched.Executor.ownerInstanceId e) 0 do
            match ← LeanIn.Sched.Executor.tryPushPinnedRaw e 0
                (LeanIn.Task.Item.sendable itemA).val with
            | .accepted => pure ()
            | .refused => throw (IO.userError "processTest: item A was refused")
            match ← LeanIn.Sched.Executor.takeFor e 0 with
            | some it => it.fireWith 0
            | none => throw (IO.userError "processTest: item A was not taken")
            match ← LeanIn.Sched.Executor.takeFor e 0 with
            | some it => it.fireWith 0
            | none => throw (IO.userError "processTest: item B was not taken")
            match ← LeanIn.Sched.Executor.takeFor e 0 with
            | some it => it.fireWith 0
            | none => throw (IO.userError "processTest: item C was not taken")
          pure (.ok ())
        catch err => pure (.error (.scenario (toString err)))
      match result with
      | .error f => pure (.error f)
      | .ok () => do
          let af ← aFailure.get
          let cf ← cFailure.get
          match af, cf with
          | some msg, _ => pure (.error (.scenario msg))
          | _, some msg => pure (.error (.scenario msg))
          | none, none => do
              let itemD := LeanIn.Task.Item.ofAction do
                match ← lpRef.get with
                | none =>
                    throw (IO.userError
                      "processTest: the carrier loop was not published before retrying release")
                | some lp => do
                    let mut released := false
                    let mut attempts : Nat := 0
                    let mut lastMessage := ""
                    while !released && attempts < 64 do
                      attempts := attempts + 1
                      let _ ← LeanIn.Runtime.Io.CarrierLoop.driveOnce lp true
                      let round : Except IO.Error Unit ←
                        try
                          lp.shutdownAndFree
                          pure (.ok ())
                        catch err => pure (.error err)
                      match round with
                      | .ok () => released := true
                      | .error err => lastMessage := toString err
                    unless released do
                      throw (IO.userError
                        s!"processTest: the release did not succeed within 64 pump rounds: {lastMessage}")
                    say "process|release|route=pinned|case=cancel|attempt=2|result=ok"
              let dResult : Except ScenarioFailure Unit ←
                try
                  LeanIn.Sched.LaneProvenance.withLane (LeanIn.Sched.Executor.ownerInstanceId e) 0 do
                    match ← LeanIn.Sched.Executor.tryPushPinnedRaw e 0
                        (LeanIn.Task.Item.sendable itemD).val with
                    | .accepted => pure ()
                    | .refused => throw (IO.userError "processTest: item D was refused")
                    match ← LeanIn.Sched.Executor.takeFor e 0 with
                    | some it => it.fireWith 0
                    | none => throw (IO.userError "processTest: item D was not taken")
                  pure (.ok ())
                catch err => pure (.error (.scenario (toString err)))
              match dResult with
              | .error f => pure (.error f)
              | .ok () => do
                  let lp2 ← LeanIn.Runtime.Io.CarrierLoop.new
                  lp2.bootstrap
                  LeanIn.Runtime.Io.registerCarrierLoop lp2
                  let killProg : LeanIn.Task.EAsync IO.Error Unit := do
                    let r ← capture
                      (LeanIn.Net.Process.spawnPinned self #["child", "block", fifo] "" none)
                    match r with
                    | .error (.refused message) =>
                        throw (IO.userError
                          s!"processTest: the kill-control launch was refused: {message}")
                    | .error (.spawnFailed status name) =>
                        throw (IO.userError
                          s!"processTest: the kill-control launch failed to spawn ({status}) for {name}")
                    | .ok p => do
                        let _ ← LeanIn.Net.Process.kill p 9
                        monadLift (say
                          "process|kill|route=pinned|case=kill-control|signal=9|result=ok")
                        let t ← LeanIn.Net.Process.wait p
                        monadLift (say (terminationRecord "pinned" "kill-control" t))
                  let killOutcome ← LeanIn.Runtime.runOn lp2 e killProg
                  match killOutcome with
                  | .error err => do
                      let _cleanup : Option IO.Error ←
                        try
                          lp2.shutdownAndFree
                          pure none
                        catch e => pure (some e)
                      pure (.error (.scenario s!"the kill-control program failed: {err}"))
                  | .ok () => do
                      let released? : Option IO.Error ←
                        try
                          lp2.shutdownAndFree
                          pure none
                        catch err => pure (some err)
                      match released? with
                      | some err =>
                          pure (.error (.scenario s!"the kill-control release failed: {err}"))
                      | none => do
                          say "process|release|route=pinned|case=kill-control|attempt=1|result=ok"
                          pure (.ok ())
  catch err => pure (.error (.scenario (toString err)))

/-! ## PP2B — cancelling a returned handle's wait never signals the child -/

private structure OwnerCarrier where
  lp      : LeanIn.Runtime.Io.CarrierLoop
  stop    : IO.Ref Bool
  freed   : IO.Ref Bool
  failure : IO.Ref (Option String)
  thread  : _root_.Task (Except IO.Error Unit)

private partial def ownerCarrierShift {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (lp : LeanIn.Runtime.Io.CarrierLoop) (stop : IO.Ref Bool) (worker : Nat) : IO Unit := do
  let mut go := true
  while go do
    match ← LeanIn.Sched.Executor.takePinned e worker with
    | some it => it.fireWith worker
    | none =>
        if ← stop.get then
          go := false
        else do
          let drove ← LeanIn.Runtime.Io.CarrierLoop.driveOnce lp true
          match ← LeanIn.Sched.Executor.takePinned e worker with
          | some it => it.fireWith worker
          | none =>
              if ← stop.get then
                go := false
              else if drove then
                pure ()
              else do
                let _ ← LeanIn.Sched.Executor.park e worker
                pure ()

private def startOwnerCarrier {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat) :
    IO OwnerCarrier := do
  let ready ← Latch.new
  let stop ← IO.mkRef false
  let freed ← IO.mkRef false
  let failure ← IO.mkRef (none : Option String)
  let lpRef ← IO.mkRef (none : Option LeanIn.Runtime.Io.CarrierLoop)
  let thread ← IO.asTask (do
      let lp? : Option LeanIn.Runtime.Io.CarrierLoop ←
        try
          let lp ← LeanIn.Runtime.Io.CarrierLoop.new
          pure (some lp)
        catch err => do
          failure.set (some (toString err))
          ready.signal
          pure none
      match lp? with
      | none => pure ()
      | some lp => do
          let body : IO Unit := do
            try
              lp.bootstrap
              LeanIn.Runtime.Io.registerCarrierLoop lp
              lpRef.set (some lp)
              ready.signal
              LeanIn.Sched.LaneProvenance.withLane
                (LeanIn.Sched.Executor.ownerInstanceId e) worker
                (ownerCarrierShift e lp stop worker)
            catch err => do
              failure.set (some (toString err))
              ready.signal
          try
            body
          finally
            unless ← freed.get do
              try lp.shutdownAndFree catch _ => pure ()) _root_.Task.Priority.dedicated
  ready.wait
  match ← lpRef.get with
  | some lp => return ⟨lp, stop, freed, failure, thread⟩
  | none => do
      match ← failure.get with
      | some msg => throw (IO.userError s!"processTest: the owner carrier did not start: {msg}")
      | none => throw (IO.userError "processTest: the owner carrier did not publish its loop")

private def p2bMode (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  try
    IO.FS.withFile ⟨fifo⟩ .readWrite fun _writer => do
      let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
      let owner ← startOwnerCarrier e 1
      let driverLp ← LeanIn.Runtime.Io.CarrierLoop.new
      driverLp.bootstrap
      LeanIn.Runtime.Io.registerCarrierLoop driverLp
      let handleCell ← LeanIn.Task.Join.new (α := Except IO.Error LeanIn.Net.Process.Process)
      let spawnAct : LeanIn.Task.EAsync IO.Error Unit := do
        let r ← capture (LeanIn.Net.Process.spawnPinned self #["child", "block", fifo] "" none)
        match r with
        | .ok p => do
            let lane? ← currentLaneIndexE e
            let laneText := match lane? with
              | some n => toString n
              | none => "-"
            monadLift (say
              s!"process|spawn|route=pinned|case=handle-cancel|result=ok|pid={LeanIn.Net.Process.pid p}|lane={laneText}")
            ioE (LeanIn.Task.Join.resolve handleCell (lanePush e 0) (.ok p))
        | .error (.refused message) =>
            ioE (LeanIn.Task.Join.resolve handleCell (lanePush e 0)
              (.error (.userError s!"processTest: the pinned launch was refused: {message}")))
        | .error (.spawnFailed status name) =>
            ioE (LeanIn.Task.Join.resolve handleCell (lanePush e 0)
              (.error (.userError
                s!"processTest: the pinned launch failed to spawn ({status}) for {name}")))
      let spawnCancel ← LeanIn.Task.Cancel.new
      let spawnItem := LeanIn.Task.Item.ofIndexed (some spawnCancel)
        (fun i => firedLane e spawnCancel spawnAct (fun _ _ => pure ()) i)
      let driverProg : LeanIn.Task.EAsync IO.Error Unit := do
        match ← monadLift (LeanIn.Sched.Executor.tryPushPinnedRaw e 1
            (LeanIn.Task.Item.sendable spawnItem).val) with
        | .accepted => pure ()
        | .refused => throw (IO.userError "processTest: the owner spawn item was refused")
        let p ← match ← awaitJoin handleCell with
          | .ok p => pure p
          | .error err => throw err
        let waitTask ← LeanIn.Task.EAsync.ofAsync
          (LeanIn.Task.Async.spawn (LeanIn.Net.Process.wait p))
        let markerCell ← ioE (LeanIn.Task.Join.new (α := Unit))
        let markerItem := LeanIn.Task.Item.ofAction
          (LeanIn.Task.Join.resolve markerCell (LeanIn.Runtime.sharedPush e) ())
        monadLift (LeanIn.Sched.Executor.submitLocal e 0
          (LeanIn.Task.Item.sendable markerItem))
        let _ ← awaitJoin markerCell
        monadLift (LeanIn.Task.Task.cancel waitTask (LeanIn.Runtime.sharedPush e)
          (.error (.userError "processTest: the parked wait was cancelled")))
        monadLift (say "process|wait|route=pinned|case=wait-cancelled|result=cancelled")
        let pid := LeanIn.Net.Process.pid p
        let releaseAttempt1 : LeanIn.Task.EAsync IO.Error Unit := do
          let failed? : Option IO.Error ← ioE (try
              owner.lp.shutdownAndFree
              pure none
            catch err => pure (some err))
          match failed? with
          | none =>
              throw (IO.userError
                "processTest: the release succeeded while the delivered child was live")
          | some err =>
              let message := sanitize (toString err)
              monadLift (say
                s!"process|release|route=pinned|case=live-after-cancel|attempt=1|result=refused|pid={pid}|message={message}")
        laneRun e 1 (lanePush e 0) releaseAttempt1
        let _ ← LeanIn.Net.Process.kill p 9
        monadLift (say "process|kill|route=pinned|case=explicit|signal=9|result=ok")
        let t ← LeanIn.Net.Process.wait p
        monadLift (say (terminationRecord "pinned" "after-kill" t))
        let releaseAttempt2 : LeanIn.Task.EAsync IO.Error Unit := do
          let failed? : Option IO.Error ← ioE (try
              owner.lp.shutdownAndFree
              pure none
            catch err => pure (some err))
          match failed? with
          | some err => throw err
          | none => do
              owner.freed.set true
              owner.stop.set true
              monadLift (say
                "process|release|route=pinned|case=live-after-cancel|attempt=2|result=ok")
        laneRun e 1 (lanePush e 0) releaseAttempt2
      let driverOutcome ← LeanIn.Runtime.runOn driverLp e driverProg
      owner.stop.set true
      let dummy := LeanIn.Task.Item.ofAction (pure ())
      let _ ← LeanIn.Sched.Executor.tryPushPinnedRaw e 1
        (LeanIn.Task.Item.sendable dummy).val
      let threadOutcome ← IO.wait owner.thread
      let driverFree? : Option IO.Error ←
        try
          driverLp.shutdownAndFree
          pure none
        catch err => pure (some err)
      match driverOutcome with
      | .error err => pure (.error (.scenario s!"the driver program failed: {err}"))
      | .ok () => do
          match ← owner.failure.get with
          | some msg => pure (.error (.scenario s!"the owner carrier failed: {msg}"))
          | none => do
              match threadOutcome with
              | .error err =>
                  pure (.error (.scenario s!"the owner carrier thread failed: {err}"))
              | .ok () => do
                  match driverFree? with
                  | some err =>
                      pure (.error (.scenario s!"the driver loop release failed: {err}"))
                  | none => pure (.ok ())
  catch err => pure (.error (.scenario (toString err)))

/-! ## PP3 — promotion of a spawn-created stdio end to the owner's pinned route -/

/-- Lift an async computation into the pinned route: its failure becomes the pinned step's failure, and a
completion resumes on the connection's carrier. -/
private def pinnedAsync {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Runtime.Pinned α :=
  LeanIn.Runtime.Pinned.awaitShared (LeanIn.Runtime.Shared.ofEAsync a)

/-- Read through a pinned connection until `total` bytes have arrived, capping each call at `cap`, refusing an
end of stream, an empty chunk, or a chunk beyond the request before the expected count is complete. -/
private def readPinnedChunksAux (pc : LeanIn.Runtime.PinnedConn) (cap total received : Nat)
    (chunks : Array ByteArray) : Nat → LeanIn.Runtime.Pinned (Array ByteArray)
  | 0 => throw (.userError
    s!"processTest: the promoted stream delivered only {received} of {total} bytes")
  | fuel + 1 => do
      if received >= total then
        pure chunks
      else do
        let want := min cap (total - received)
        match ← LeanIn.Runtime.PinnedConn.recv pc want.toUInt64 with
        | none =>
            throw (.userError
              s!"processTest: the promoted stream reached end of stream after {received} of {total} bytes")
        | some chunk =>
            if chunk.size == 0 then
              throw (.userError "processTest: the promoted stream returned an empty chunk")
            else if chunk.size > want then
              throw (.userError
                s!"processTest: the promoted stream returned {chunk.size} bytes for a {want}-byte request")
            else
              readPinnedChunksAux pc cap total (received + chunk.size) (chunks.push chunk) fuel

private def readPinnedChunks (pc : LeanIn.Runtime.PinnedConn) (cap total : Nat) :
    LeanIn.Runtime.Pinned (Array ByteArray) :=
  readPinnedChunksAux pc cap total 0 #[] 1024

/-- The serve record's success form, emitted from the body's entry so it precedes the body's I/O. -/
private def pp3ServeOk (route label : String) : LeanIn.Runtime.Pinned Unit :=
  pinnedAsync (ioE (say s!"process|serve|route={route}|case={label}|result=ok"))

/-- A body that records only its own entry, leaving every stdio end untouched. A refusal means it never runs;
a success where a refusal is expected still produces the success record the detector sees. -/
private def pp3NoopBody (route label : String) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun _ => do
  pp3ServeOk route label

/-- Attempt `Conn.servePinned` on `conn`, consuming its refusal as the serve record's refused form rather than
letting it escape unrecorded. -/
private def servePinnedAttempt {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (route label : String) (conn : LeanIn.Runtime.Conn)
    (body : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit) :
    LeanIn.Task.EAsync IO.Error Unit := do
  try
    LeanIn.Runtime.Conn.servePinned e conn body
  catch err =>
    monadLift (say
      s!"process|serve|route={route}|case={label}|result=refused|message={sanitize (toString err)}")

/-- The promotion body: write the fixed payload to the child's stdin through the ordinary adapter, read the
echo from the promoted stdout end through the pinned wrapper, and report both bodies. -/
private def pp3PromoteBody (stdinC : LeanIn.Runtime.Conn) :
    LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
  pp3ServeOk "carrier" "promote"
  let stream := LeanIn.Net.Pipe.connectedStream
  let accepted ← pinnedAsync (writeAll stream stdinC stdioPayload)
  pinnedAsync (ioE (say
    s!"process|stdio|route=carrier|case=promote|op=write|channel=stdin|bytes={hexBytes stdioPayload}|accepted={accepted}"))
  let outChunks ← readPinnedChunks pc 8 stdioPayload.size
  let out := concatChunks outChunks
  pinnedAsync (ioE (say
    s!"process|stdio|route=carrier|case=promote|op=bytes|channel=stdout|bytes={hexBytes out}"))

/-- The owner-lane phases: an unpinned carrier-route child whose stdout is promoted before any I/O on it, then a
born-pinned child whose stdout end is offered to `Conn.servePinned` and refused without consuming the end. -/
private def pp3OwnerProgram {cap : Nat} (e : LeanIn.Runtime.Executor cap) (self : String) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let r ← spawnC self #["child", "echo"] "" none
  match ← describeSpawn "carrier" "promote" r with
  | none => throw (.userError "processTest: the carrier echo child was not spawned")
  | some p => do
      let stdinC ← requireConn "stdin" (LeanIn.Net.Process.stdin p)
      let stdoutC ← requireConn "stdout" (LeanIn.Net.Process.stdout p)
      servePinnedAttempt e "carrier" "promote" stdoutC (pp3PromoteBody stdinC)
      let stream := LeanIn.Net.Pipe.connectedStream
      stream.close stdinC
      monadLift (say "process|stdio|route=carrier|case=promote|op=close|channel=stdin|result=ok")
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord "carrier" "promote" t))
  let r2 ← capture (LeanIn.Net.Process.spawnPinned self #["child", "echo"] "" none)
  let lane? ← currentLaneIndexE e
  match ← describePinnedSpawn "pinned-refusal" lane? r2 with
  | none => throw (.userError "processTest: the pinned echo child was not spawned")
  | some p => do
      let stdinC ← requireConn "stdin" (LeanIn.Net.Process.stdin p)
      let stdoutC ← requireConn "stdout" (LeanIn.Net.Process.stdout p)
      servePinnedAttempt e "pinned" "pinned-refusal" stdoutC
        (pp3NoopBody "pinned" "pinned-refusal")
      let stream := LeanIn.Net.Pipe.connectedStream
      stream.close stdinC
      monadLift (say
        "process|stdio|route=pinned|case=pinned-refusal|op=close|channel=stdin|result=ok")
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord "pinned" "pinned-refusal" t))

private def pp3DefaultSpawn (self : String) :
    LeanIn.Task.EAsync IO.Error LeanIn.Net.Process.Process := do
  let r ← spawnC self #["child", "echo"] "" none
  match ← describeSpawn "default" "default-unpromoted" r with
  | some p => pure p
  | none => throw (.userError "processTest: the default-route echo child was not spawned")

/-- Close the default-route child's stdin without a stdio record and await its termination on the default
route. -/
private def pp3DefaultFinish (p : LeanIn.Net.Process.Process) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let stream := LeanIn.Net.Pipe.connectedStream
  let stdinC ← requireConn "stdin" (LeanIn.Net.Process.stdin p)
  stream.close stdinC
  let t ← LeanIn.Net.Process.wait p
  monadLift (say (terminationRecord "default" "default-unpromoted" t))

private def pp3Body {cap : Nat} (e : LeanIn.Runtime.Executor cap) (self : String) :
    IO (Except ScenarioFailure Unit) := do
  match ← runCarrierProgram e (pp3OwnerProgram e self) with
  | .error f => pure (.error f)
  | .ok () => do
      match ← runDefault (pp3DefaultSpawn self) with
      | .error f => pure (.error f)
      | .ok p => do
          let serveProg : LeanIn.Task.EAsync IO.Error Unit := do
            let stdoutC ← requireConn "stdout" (LeanIn.Net.Process.stdout p)
            servePinnedAttempt e "default" "default-unpromoted" stdoutC
              (pp3NoopBody "default" "default-unpromoted")
          match ← runCarrierProgram e serveProg with
          | .error f => pure (.error f)
          | .ok () => do
              match ← runDefault (pp3DefaultFinish p) with
              | .error f => pure (.error f)
              | .ok () => do
                  let stopFailure? : Option String ←
                    try
                      LeanIn.Runtime.Io.stop
                      pure none
                    catch err => pure (some (toString err))
                  match stopFailure? with
                  | some msg =>
                      pure (.error (.scenario
                        s!"processTest: the default context did not stop: {msg}"))
                  | none => pure (.ok ())

private def pp3Mode (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let _ := tmp
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  withStartedCarriers e 2 (pp3Body e self)

/-! ## PP4 — a pinned wait parked across an owner-executor stop still resolves -/

private def pp4Mode (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  try
    let e1 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    let e2 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    let owner ← startOwnerCarrier e1 0
    let result ← withStartedCarriers e2 1 (do
      try
        let handleRef ← IO.mkRef (none : Option (Except IO.Error LeanIn.Net.Process.Process))
        let handleReady ← Latch.new
        let spawnAct : LeanIn.Task.EAsync IO.Error Unit := do
          let r ← capture (LeanIn.Net.Process.spawnPinned self #["child", "block", fifo] "" none)
          match r with
          | .ok p => do
              ioE (handleRef.set (some (.ok p)))
              ioE handleReady.signal
          | .error (.refused message) => do
              ioE (handleRef.set (some (.error
                (.userError s!"Process.spawnPinned refused: {message}"))))
              ioE handleReady.signal
              throw (IO.userError s!"processTest: the pinned block child was refused: {message}")
          | .error (.spawnFailed status name) => do
              ioE (handleRef.set (some (.error
                (.userError s!"Process.spawnPinned failed to spawn ({status}) for {name}"))))
              ioE handleReady.signal
              throw (IO.userError
                s!"processTest: the pinned block child failed to spawn ({status}) for {name}")
        let (spawnItem, spawnRun) ← makeOwnerLaneItem e1 0 spawnAct
        match ← LeanIn.Sched.Executor.tryPushPinnedRaw e1 0
            (LeanIn.Task.Item.sendable spawnItem).val with
        | .accepted => pure ()
        | .refused => throw (IO.userError "processTest: the owner spawn item was refused")
        handleReady.wait
        awaitLaneRun spawnRun
        let p ← match ← handleRef.get with
          | some (.ok p) => pure p
          | some (.error err) => throw err
          | none => throw (IO.userError "processTest: the spawn item did not publish a handle")
        let release ← Latch.new
        let writer ← startFifoWriter fifo release
        -- W runs on E2's lane and parks on wait; the probe queued behind W runs only after that park, so the
        -- stop provably precedes the FIFO release.
        let probeGate ← Latch.new
        let wAct : LeanIn.Task.EAsync IO.Error Unit := do
          let waiter? ← currentLaneIndexE e2
          let t ← LeanIn.Net.Process.wait p
          let laneAfter? ← currentLaneIndexE e2
          monadLift (say (pinnedWaitRecord "stop-recovery" t laneAfter? waiter?))
        let (itemW, runW) ← makeLaneItem e2 0 wAct
        let probeItem := LeanIn.Task.Item.ofAction probeGate.signal
        lanePush e2 0 itemW
        lanePush e2 0 probeItem
        probeGate.wait
        LeanIn.Sched.Executor.stop e1
        release.signal
        joinFifoWriter writer
        awaitLaneRun runW
        owner.stop.set true
        pure (.ok ())
      catch err => pure (.error (.scenario (toString err))))
    owner.stop.set true
    let threadOutcome ← IO.wait owner.thread
    match ← owner.failure.get with
    | some msg => pure (.error (.scenario s!"the E1 owner carrier failed: {msg}"))
    | none =>
        match threadOutcome with
        | .error err =>
            pure (.error (.scenario s!"the E1 owner carrier thread failed: {err}"))
        | .ok () => pure result
  catch err => pure (.error (.scenario (toString err)))

/-! ## SS1-SS4 — scoped spawn contract drivers -/

/-- A block child whose spawn record carries the scenario's own route and case. -/
private def spawnBlockLabeled (route label self fifo : String) :
    LeanIn.Task.EAsync IO.Error LeanIn.Net.Process.Process := do
  let r ← spawnC self #["child", "block", fifo] "" none
  match ← describeSpawn route label r with
  | some p => pure p
  | none => throw (.userError "processTest: the block child was not spawned")

/-- One manual spawn-without-bracket control on a fresh carrier loop: spawn a block child, optionally record a
body-error annotation without waiting or killing, attempt the release and require its refusal to name the
spawned pid, then kill, wait, and retry the release with the FIFO writer held throughout. -/
private def manualBlockLeakControl (route label self tmp : String) (annotate : Bool) :
    IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  try
    IO.FS.withFile ⟨fifo⟩ .readWrite fun _writer => do
      let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
      let lp ← LeanIn.Runtime.Io.CarrierLoop.new
      lp.bootstrap
      LeanIn.Runtime.Io.registerCarrierLoop lp
      match ← LeanIn.Runtime.runOn lp e (spawnBlockLabeled route label self fifo) with
      | .error err => do
          try lp.shutdownAndFree catch _ => pure ()
          pure (.error (.scenario s!"the {label} control spawn program failed: {err}"))
      | .ok p => do
          let pid := LeanIn.Net.Process.pid p
          if annotate then
            say s!"process|bracket|route={route}|case={label}|result=error"
          let refused? : Option IO.Error ←
            try
              lp.shutdownAndFree
              pure none
            catch err => pure (some err)
          match refused? with
          | none =>
              pure (.error (.scenario
                s!"the {label} release succeeded while its child was live"))
          | some err => do
              let message := sanitize (toString err)
              say s!"process|release|route={route}|case={label}|attempt=1|result=refused|pid={pid}|message={message}"
              match ← LeanIn.Runtime.runOn lp e (killWaitProg route label p) with
              | .error err2 =>
                  pure (.error (.scenario s!"kill/wait after the refusal failed: {err2}"))
              | .ok () => do
                  let retry? : Option IO.Error ←
                    try
                      lp.shutdownAndFree
                      pure none
                    catch err3 => pure (some err3)
                  match retry? with
                  | none => do
                      say s!"process|release|route={route}|case={label}|attempt=2|result=ok"
                      pure (.ok ())
                  | some err3 =>
                      pure (.error (.scenario s!"the retried release failed: {err3}"))
  catch err => pure (.error (.scenario (toString err)))

/-- Run scenario phases in order, stopping at the first failed one. -/
private def runPhases (phases : List (IO (Except ScenarioFailure Unit))) :
    IO (Except ScenarioFailure Unit) := do
  let mut result : Except ScenarioFailure Unit := .ok ()
  for phase in phases do
    match result with
    | .error _ => pure ()
    | .ok () =>
        match ← phase with
        | .error f => result := .error f
        | .ok () => pure ()
  pure result

/-! ## SS1 — the happy path reaps, on both routes, with the ESRCH render pinned by same-run observation -/

private def ss1Phase0 (self tmp : String) : IO (Except ScenarioFailure Unit) :=
  manualBlockLeakControl "carrier" "control" self tmp false

private def ss1Phase1 (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  try
    IO.FS.withFile ⟨fifo⟩ .readWrite fun _writer => do
      let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
      let lp ← LeanIn.Runtime.Io.CarrierLoop.new
      lp.bootstrap
      LeanIn.Runtime.Io.registerCarrierLoop lp
      let prog : LeanIn.Task.EAsync IO.Error Unit := do
        let r ← LeanIn.Net.Process.withSpawn self #["child", "block", fifo] "" none none none none (fun _ => pure ())
        match r with
        | .ok () => monadLift (say "process|bracket|route=carrier|case=no-wait|result=ok")
        | .error (.refused message) =>
            throw (IO.userError s!"processTest: the bracket launch was refused: {message}")
        | .error (.spawnFailed status name) =>
            throw (IO.userError s!"processTest: the bracket launch failed ({status}) for {name}")
      match ← LeanIn.Runtime.runOn lp e prog with
      | .error err => do
          try lp.shutdownAndFree catch _ => pure ()
          pure (.error (.scenario s!"the carrier bracket program failed: {err}"))
      | .ok () => do
          let refused? : Option IO.Error ←
            try
              lp.shutdownAndFree
              pure none
            catch err => pure (some err)
          match refused? with
          | none => do
              say "process|release|route=carrier|case=no-wait|attempt=1|result=ok"
              pure (.ok ())
          | some err =>
              pure (.error (.scenario
                s!"the no-wait release refused after the bracket returned: {err}"))
  catch err => pure (.error (.scenario (toString err)))

private def ss1Phase2a (self : String) : IO (Except ScenarioFailure Unit) := do
  try
    let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    let lp ← LeanIn.Runtime.Io.CarrierLoop.new
    lp.bootstrap
    LeanIn.Runtime.Io.registerCarrierLoop lp
    let prog : LeanIn.Task.EAsync IO.Error Unit := do
      let r ← spawnC self #["child", "exit", "7"] "" none
      match ← describeSpawn "carrier" "render" r with
      | none => throw (.userError "processTest: the render child was not spawned")
      | some p => do
          let t ← LeanIn.Net.Process.wait p
          monadLift (say (terminationRecord "carrier" "render" t))
          let refused ← try
              let _ ← LeanIn.Net.Process.kill p 9
              pure false
            catch err =>
              monadLift (say
                s!"process|kill|route=carrier|case=render|signal=9|result=refused|message={sanitize (toString err)}")
              pure true
          unless refused do
            throw (.userError "processTest: kill after the child exited was not refused")
    match ← LeanIn.Runtime.runOn lp e prog with
    | .error err => do
        try lp.shutdownAndFree catch _ => pure ()
        pure (.error (.scenario s!"the render program failed: {err}"))
    | .ok () => do
        let failed? : Option IO.Error ←
          try
            lp.shutdownAndFree
            pure none
          catch err => pure (some err)
        match failed? with
        | some err => pure (.error (.scenario s!"the render phase release failed: {err}"))
        | none => pure (.ok ())
  catch err => pure (.error (.scenario (toString err)))

private def ss1Phase2b (self : String) : IO (Except ScenarioFailure Unit) := do
  try
    let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    let lp ← LeanIn.Runtime.Io.CarrierLoop.new
    lp.bootstrap
    LeanIn.Runtime.Io.registerCarrierLoop lp
    let prog : LeanIn.Task.EAsync IO.Error Unit := do
      let body : LeanIn.Net.Process.Process → LeanIn.Task.EAsync IO.Error Unit := fun p => do
        let t ← LeanIn.Net.Process.wait p
        monadLift (say (terminationRecord "carrier" "self-reap" t))
      let r ← LeanIn.Net.Process.withSpawn self #["child", "exit", "7"] "" none none none none body
      match r with
      | .ok () => monadLift (say "process|bracket|route=carrier|case=self-reap|result=ok")
      | .error (.refused message) =>
          throw (IO.userError s!"processTest: the self-reap launch was refused: {message}")
      | .error (.spawnFailed status name) =>
          throw (IO.userError
            s!"processTest: the self-reap launch failed ({status}) for {name}")
    match ← LeanIn.Runtime.runOn lp e prog with
    | .error err => do
        try lp.shutdownAndFree catch _ => pure ()
        pure (.error (.scenario s!"the self-reap program failed: {err}"))
    | .ok () => do
        let failed? : Option IO.Error ←
          try
            lp.shutdownAndFree
            pure none
          catch err => pure (some err)
        match failed? with
        | some err => pure (.error (.scenario s!"the self-reap release failed: {err}"))
        | none => do
            say "process|release|route=carrier|case=self-reap|attempt=1|result=ok"
            pure (.ok ())
  catch err => pure (.error (.scenario (toString err)))

private def ss1Phase3 (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  try
    IO.FS.withFile ⟨fifo⟩ .readWrite fun _writer => do
      let prog : LeanIn.Task.EAsync IO.Error Unit := do
        let r ← LeanIn.Net.Process.withSpawn self #["child", "block", fifo] "" none none none none (fun _ => pure ())
        match r with
        | .ok () => monadLift (say "process|bracket|route=default|case=no-wait|result=ok")
        | .error (.refused message) =>
            throw (IO.userError s!"processTest: the default bracket launch was refused: {message}")
        | .error (.spawnFailed status name) =>
            throw (IO.userError
              s!"processTest: the default bracket launch failed ({status}) for {name}")
      match ← runDefault prog with
      | .error f => pure (.error f)
      | .ok () => do
          let refused? : Option IO.Error ←
            try
              LeanIn.Runtime.Io.stop
              pure none
            catch err => pure (some err)
          match refused? with
          | none => do
              say "process|release|route=default|case=no-wait|attempt=1|result=ok"
              pure (.ok ())
          | some err =>
              pure (.error (.scenario
                s!"the default no-wait release refused after the bracket returned: {err}"))
  catch err => pure (.error (.scenario (toString err)))

private def ss1Mode (self tmp : String) : IO (Except ScenarioFailure Unit) :=
  runPhases [ss1Phase0 self tmp, ss1Phase1 self tmp, ss1Phase2a self, ss1Phase2b self,
    ss1Phase3 self tmp]

/-! ## SS2 — a body error before any wait still reaps, and the error is preserved -/

private def ss2Phase0 (self tmp : String) : IO (Except ScenarioFailure Unit) :=
  manualBlockLeakControl "carrier" "probe" self tmp true

private def ss2Phase1 (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  try
    IO.FS.withFile ⟨fifo⟩ .readWrite fun _writer => do
      let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
      let lp ← LeanIn.Runtime.Io.CarrierLoop.new
      lp.bootstrap
      LeanIn.Runtime.Io.registerCarrierLoop lp
      let prog : LeanIn.Task.EAsync IO.Error Unit := do
        let body : LeanIn.Net.Process.Process → LeanIn.Task.EAsync IO.Error Unit :=
          fun _ => throw (IO.userError "ss2-body-sentinel")
        let bracket : LeanIn.Task.EAsync IO.Error
            (Except LeanIn.Net.Process.SpawnError Unit) :=
          LeanIn.Net.Process.withSpawn self #["child", "block", fifo] "" none none none none body
        let errorRecorded ← try
            let _ ← bracket
            pure false
          catch err =>
            monadLift (say
              s!"process|bracket|route=carrier|case=body-error|result=error|message={sanitize (toString err)}")
            pure true
        unless errorRecorded do
          throw (IO.userError "processTest: the bracket body error did not surface on the channel")
      match ← LeanIn.Runtime.runOn lp e prog with
      | .error err => do
          try lp.shutdownAndFree catch _ => pure ()
          pure (.error (.scenario s!"the body-error bracket program failed: {err}"))
      | .ok () => do
          let refused? : Option IO.Error ←
            try
              lp.shutdownAndFree
              pure none
            catch err => pure (some err)
          match refused? with
          | none => do
              say "process|release|route=carrier|case=body-error|attempt=1|result=ok"
              pure (.ok ())
          | some err =>
              pure (.error (.scenario
                s!"the body-error release refused after the bracket returned: {err}"))
  catch err => pure (.error (.scenario (toString err)))

private def ss2Mode (self tmp : String) : IO (Except ScenarioFailure Unit) :=
  runPhases [ss2Phase0 self tmp, ss2Phase1 self tmp]

/-! ## SS3 — cancelling the enclosing task mid-body still reaps, exactly once -/

private def ss3Phase0 (self tmp : String) : IO (Except ScenarioFailure Unit) :=
  manualBlockLeakControl "carrier" "control" self tmp false

private def ss3Phase1 (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  try
    IO.FS.withFile ⟨fifo⟩ .readWrite fun _writer => do
      let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
      let lp ← LeanIn.Runtime.Io.CarrierLoop.new
      lp.bootstrap
      LeanIn.Runtime.Io.registerCarrierLoop lp
      let parkedCell ← LeanIn.Task.Join.new (α := Unit)
      let chan ← LeanIn.Task.Sync.Channel.new Unit 1
      let prog : LeanIn.Task.EAsync IO.Error Unit := do
        let bracketAct : LeanIn.Task.EAsync IO.Error Unit := do
          let body : LeanIn.Net.Process.Process → LeanIn.Task.EAsync IO.Error Unit := fun _ => do
            monadLift (say "process|bracket|route=carrier|case=parked|result=parked")
            ioE (LeanIn.Task.Join.resolve parkedCell (LeanIn.Runtime.sharedPush e) ())
            let r ← (LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Sync.Channel.recv chan) :
              LeanIn.Task.EAsync IO.Error (LeanIn.Task.Sync.RecvResult Unit))
            match r with
            | .closed => throw (.userError "processTest: the parked channel closed instead of parking")
            | .empty => throw (.userError "processTest: the blocking receive reported empty instead of parking")
            | .value _ => throw (.userError "processTest: the parked channel delivered a value")
          let r ← LeanIn.Net.Process.withSpawn self #["child", "block", fifo] "" none none none none body
          match r with
          | .ok () => throw (.userError "processTest: the cancelled bracket completed normally")
          | .error (.refused message) =>
              throw (.userError s!"processTest: the bracket launch was refused: {message}")
          | .error (.spawnFailed status name) =>
              throw (.userError s!"processTest: the bracket launch failed ({status}) for {name}")
        let task ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn bracketAct)
        let _ ← awaitJoin parkedCell
        let sentinel : Except IO.Error Unit := .error (.userError "ss3-cancelled")
        monadLift (LeanIn.Task.Task.cancel task (LeanIn.Runtime.sharedPush e) sentinel)
        let settled ← awaitJoin task.cell
        match settled with
        | .ok () =>
            throw (.userError "processTest: the cancelled bracket settled with a value")
        | .error err =>
            monadLift (say
              s!"process|bracket|route=carrier|case=cancel|result=cancelled|value={sanitize (toString err)}")
      match ← LeanIn.Runtime.runOn lp e prog with
      | .error err => do
          try lp.shutdownAndFree catch _ => pure ()
          pure (.error (.scenario s!"the cancel bracket program failed: {err}"))
      | .ok () => do
          let refused? : Option IO.Error ←
            try
              lp.shutdownAndFree
              pure none
            catch err => pure (some err)
          match refused? with
          | none => do
              say "process|release|route=carrier|case=cancel|attempt=1|result=ok"
              pure (.ok ())
          | some err =>
              pure (.error (.scenario
                s!"the release refused after the cancelled bracket settled: {err}"))
  catch err => pure (.error (.scenario (toString err)))

private def ss3Mode (self tmp : String) : IO (Except ScenarioFailure Unit) :=
  runPhases [ss3Phase0 self tmp, ss3Phase1 self tmp]

/-! ## SS4 — the pinned variant reaps on its owner lane; pinned validation is delegated verbatim -/

/-- Phase B: a genuinely loop-less firing on a fresh executor with no carriers started, driven by a fresh
helper thread that never owns a CarrierLoop. The thread enters lane 1 through `withLane`, runs the
`withSpawnPinned` actor step inline under an owner-capable pinned-routed context, and drains lane 1's pinned
queue with `fireWith 1` until the bracket's outcome arrives. -/
private def ss4PhaseB (self : String) : IO (Except ScenarioFailure Unit) := do
  try
    let eB ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
    let outcomeRef ← IO.mkRef
      (none : Option (Except IO.Error (Except LeanIn.Net.Process.SpawnError Unit)))
    let done ← Latch.new
    let failure ← IO.mkRef (none : Option String)
    let thread ← IO.asTask (do
        try
          LeanIn.Sched.LaneProvenance.withLane
              (LeanIn.Sched.Executor.ownerInstanceId eB) 1 do
            let cancel ← LeanIn.Task.Cancel.new
            let stopCap := LeanIn.Sched.Executor.ownerStop eB
              (LeanIn.Sched.Executor.workerId eB 1)
            let ctx := LeanIn.Task.Ctx.at cancel
              (fun n it => lanePush eB n it) (lanePush eB 1)
              (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw eB n it)
              (LeanIn.Sched.Executor.ownerToken eB) {} 1 none (some stopCap)
              (LeanIn.Runtime.ownerIdentities eB)
            let bracket := LeanIn.Net.Process.withSpawnPinned self #["child", "exit", "0"] "" none
              (fun _ => pure ())
            bracket.step (fun r _ => outcomeRef.set (some r)) ctx
            let mut rounds : Nat := 0
            let mut finished := false
            while !finished && rounds < 1024 do
              rounds := rounds + 1
              match ← LeanIn.Sched.Executor.takePinned eB 1 with
              | some it => it.fireWith 1
              | none => pure ()
              match ← outcomeRef.get with
              | some _ => finished := true
              | none => pure ()
        catch err => failure.set (some (toString err))
        done.signal) _root_.Task.Priority.dedicated
    done.wait
    let threadOutcome ← IO.wait thread
    match ← failure.get with
    | some msg => pure (.error (.scenario s!"the loop-less actor failed: {msg}"))
    | none =>
        match threadOutcome with
        | .error err =>
            pure (.error (.scenario s!"the loop-less actor thread failed: {err}"))
        | .ok () => do
            match ← outcomeRef.get with
            | none =>
                pure (.error (.scenario
                  "the loop-less bracket attempt produced no outcome"))
            | some r =>
                match r with
                | .ok (.error (.refused message)) => do
                    say s!"process|bracket|route=pinned|case=no-carrier-loop|result=refused|message={sanitize message}"
                    pure (.ok ())
                | .ok (.error (.spawnFailed status name)) =>
                    pure (.error (.scenario
                      s!"the loop-less bracket attempt failed to spawn ({status}) for {name}"))
                | .ok (.ok _) =>
                    pure (.error (.scenario
                      "the loop-less bracket attempt produced a process"))
                | .error err =>
                    pure (.error (.scenario
                      s!"the loop-less bracket attempt errored on its channel: {err}"))
  catch err => pure (.error (.scenario (toString err)))

private def ss4Mode (self tmp : String) : IO (Except ScenarioFailure Unit) := do
  let fifo := tmp ++ "/block.fifo"
  try
    IO.FS.withFile ⟨fifo⟩ .readWrite fun _writer => do
      let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
      let owner ← startOwnerCarrier e 1
      let phaseAAct : LeanIn.Task.EAsync IO.Error Unit := do
        let body : LeanIn.Net.Process.Process → LeanIn.Task.EAsync IO.Error Unit := fun p => do
          let lane? ← currentLaneIndexE e
          let laneText := match lane? with
            | some n => toString n
            | none => "-"
          monadLift (say s!"process|bracket|route=pinned|case=body|lane={laneText}")
          monadLift (say
            s!"process|spawn|route=pinned|case=body|result=ok|pid={LeanIn.Net.Process.pid p}|lane={laneText}")
          pure ()
        let r ← LeanIn.Net.Process.withSpawnPinned self #["child", "block", fifo] "" none body
        match r with
        | .ok () => monadLift (say "process|bracket|route=pinned|case=body|result=ok")
        | .error (.refused message) =>
            throw (IO.userError s!"processTest: the pinned bracket launch was refused: {message}")
        | .error (.spawnFailed status name) =>
            throw (IO.userError
              s!"processTest: the pinned bracket launch failed ({status}) for {name}")
      let (phaseAItem, phaseARun) ← makeOwnerLaneItem e 1 phaseAAct
      match ← LeanIn.Sched.Executor.tryPushPinnedRaw e 1
          (LeanIn.Task.Item.sendable phaseAItem).val with
      | .accepted => pure ()
      | .refused => throw (IO.userError "processTest: the phase-A owner item was refused")
      awaitLaneRun phaseARun
      match ← ss4PhaseB self with
      | .error f => do
          owner.stop.set true
          owner.freed.set true
          let dummy := LeanIn.Task.Item.ofAction (pure ())
          let _ ← LeanIn.Sched.Executor.tryPushPinnedRaw e 1
            (LeanIn.Task.Item.sendable dummy).val
          let _ ← IO.wait owner.thread
          pure (.error f)
      | .ok () => do
          let releaseAct : LeanIn.Task.EAsync IO.Error Unit := do
            let failed? : Option IO.Error ← ioE (try
                owner.lp.shutdownAndFree
                pure none
              catch err => pure (some err))
            match failed? with
            | some err =>
                throw (.userError
                  s!"processTest: the pinned teardown release refused: {err}")
            | none => do
                ioE (owner.freed.set true)
                ioE (owner.stop.set true)
                monadLift (say "process|release|route=pinned|case=teardown|attempt=1|result=ok")
          let (releaseItem, releaseRun) ← makeOwnerLaneItem e 1 releaseAct
          match ← LeanIn.Sched.Executor.tryPushPinnedRaw e 1
              (LeanIn.Task.Item.sendable releaseItem).val with
          | .accepted => pure ()
          | .refused =>
              throw (IO.userError "processTest: the release owner item was refused")
          awaitLaneRun releaseRun
          let threadOutcome ← IO.wait owner.thread
          match ← owner.failure.get with
          | some msg => pure (.error (.scenario s!"the owner carrier failed: {msg}"))
          | none =>
              match threadOutcome with
              | .error err =>
                  pure (.error (.scenario s!"the owner carrier thread failed: {err}"))
              | .ok () => pure (.ok ())
  catch err => pure (.error (.scenario (toString err)))

/-! ## SF1–SF3 — caller-owned stdio descriptor options -/

private def slotKind : Option LeanIn.Runtime.Conn → String
  | some _ => "some"
  | none => "none"

/-- Emit an sf spawn record binding each stdio accessor's kind: `some` for a managed pipe end, `none` for a
caller-owned inherited descriptor. -/
private def describeFdSpawn (route label : String)
    (r : Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process) :
    LeanIn.Task.EAsync IO.Error (Option LeanIn.Net.Process.Process) := do
  match r with
  | .ok p =>
      let stdinKind := slotKind (LeanIn.Net.Process.stdin p)
      let stdoutKind := slotKind (LeanIn.Net.Process.stdout p)
      let stderrKind := slotKind (LeanIn.Net.Process.stderr p)
      monadLift (say
        s!"process|spawn|route={route}|case={label}|result=ok|pid={LeanIn.Net.Process.pid p}|stdin={stdinKind}|stdout={stdoutKind}|stderr={stderrKind}")
      pure (some p)
  | .error (.spawnFailed status name) =>
      monadLift (say
        s!"process|spawn|route={route}|case={label}|result=spawnFailed|status={status}|name={name}")
      pure none
  | .error (.refused message) =>
      monadLift (say
        s!"process|spawn|route={route}|case={label}|result=refused|message={sanitize message}")
      pure none

/-- One echo roundtrip over the given caller-owned descriptor options: bind the three accessors' kinds on the
spawn record, check they match the requested slots, write the fixed payload through the pipe-backed stdin, read
the fixed banner through the pipe-backed stderr, close stdin, and require a zero exit. -/
private def sfRoundtrip (route label self : String)
    (stdinFd stdoutFd stderrFd : Option Nat)
    (expectStdin expectStdout expectStderr : Bool) :
    LeanIn.Task.EAsync IO.Error Unit := do
  let r ← capture (LeanIn.Net.Process.spawn self #["child", "echo"] "" none
    stdinFd stdoutFd stderrFd)
  match ← describeFdSpawn route label r with
  | none => throw (.userError s!"processTest: the {label} echo child was not spawned")
  | some p => do
      let stdinEnd := LeanIn.Net.Process.stdin p
      let stdoutEnd := LeanIn.Net.Process.stdout p
      let stderrEnd := LeanIn.Net.Process.stderr p
      if stdinEnd.isSome != expectStdin || stdoutEnd.isSome != expectStdout ||
          stderrEnd.isSome != expectStderr then
        throw (.userError s!"processTest: the {label} stdio kinds did not match the requested options")
      match stdinEnd, stderrEnd with
      | some stdinC, some stderrC => do
          let stream := LeanIn.Net.Pipe.connectedStream
          let accepted ← writeAll stream stdinC stdioPayload
          monadLift (say
            s!"process|stdio|route={route}|case={label}|op=write|channel=stdin|bytes={hexBytes stdioPayload}|accepted={accepted}")
          let errChunks ← readChunks stream stderrC 8 stderrBanner.toUTF8.size
          let errBytes := concatChunks errChunks
          monadLift (say
            s!"process|stdio|route={route}|case={label}|op=bytes|channel=stderr|bytes={hexBytes errBytes}")
          if errBytes != stderrBanner.toUTF8 then
            throw (.userError s!"processTest: the {label} stderr banner did not match")
          stream.close stdinC
          let t ← LeanIn.Net.Process.wait p
          monadLift (say (terminationRecord route label t))
          match t with
          | .exited 0 => pure ()
          | _ => throw (.userError s!"processTest: the {label} echo child did not exit 0")
      | _, _ =>
          throw (.userError s!"processTest: the {label} managed pipe ends were absent")

private def sf1Program (self : String) (fd : Nat) : LeanIn.Task.EAsync IO.Error Unit := do
  sfRoundtrip "default" "sf1" self none (some fd) none true false true
  sfRoundtrip "default" "sf1-reuse" self none (some fd) none true false true

private def sf2Program (self : String) (fd : Nat) : LeanIn.Task.EAsync IO.Error Unit := do
  sfRoundtrip "default" "sf2" self none (some fd) none true false true

private def sf3Program (self : String) (fd : Nat) : LeanIn.Task.EAsync IO.Error Unit := do
  let r ← capture (LeanIn.Net.Process.spawn self
    #["child", "echo3", toString stdioPayload.size] "" none (some fd) (some fd) (some fd))
  match ← describeFdSpawn "default" "sf3" r with
  | none => throw (.userError "processTest: the sf3 echo3 child was not spawned")
  | some p => do
      if (LeanIn.Net.Process.stdin p).isSome || (LeanIn.Net.Process.stdout p).isSome ||
          (LeanIn.Net.Process.stderr p).isSome then
        throw (.userError "processTest: the sf3 handle exposed a managed pipe end")
      let t ← LeanIn.Net.Process.wait p
      monadLift (say (terminationRecord "default" "sf3" t))
      match t with
      | .exited 0 => pure ()
      | _ => throw (.userError "processTest: the sf3 echo3 child did not exit 0")

private def parseFdNumber (text : String) : Except ScenarioFailure Nat :=
  match text.toNat? with
  | some fd => .ok fd
  | none => .error (.setup s!"the descriptor number [{text}] is not a natural number")

/-- Run a default-route sf program and release the default context its spawns used before returning. -/
private def runDefaultStopped {α : Type} (prog : LeanIn.Task.EAsync IO.Error α) :
    IO (Except ScenarioFailure α) := do
  let r ← runDefault prog
  try LeanIn.Runtime.Io.stop catch _err => pure ()
  pure r

private def sf1Mode (self fdText : String) : IO (Except ScenarioFailure Unit) :=
  match parseFdNumber fdText with
  | .error f => pure (.error f)
  | .ok fd => runDefaultStopped (sf1Program self fd)

private def sf2Mode (self fdText : String) : IO (Except ScenarioFailure Unit) :=
  match parseFdNumber fdText with
  | .error f => pure (.error f)
  | .ok fd => runDefaultStopped (sf2Program self fd)

private def sf3Mode (self fdText : String) : IO (Except ScenarioFailure Unit) :=
  match parseFdNumber fdText with
  | .error f => pure (.error f)
  | .ok fd => runDefaultStopped (sf3Program self fd)

end ProcessTest

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["child", "exit", status] => ProcessTest.childExit status
  | ["child", "block", fifo] => ProcessTest.childBlock fifo
  | ["child", "echo"] => ProcessTest.childEcho
  | ["child", "echo3", nbytes] => ProcessTest.childEcho3 nbytes
  | "child" :: "env" :: report :: keys => ProcessTest.childEnvReport report keys
  | ["c1", tmp, self] => ProcessTest.finish "c1" (← ProcessTest.c1Program self tmp)
  | ["c2", _tmp, self] => ProcessTest.runCarrierScenario "c2" (ProcessTest.c2Program self)
  | ["c3", _tmp, self] => ProcessTest.runCarrierScenario "c3" (ProcessTest.c3Program self)
  | ["c4", tmp, self] => ProcessTest.finish "c4" (← ProcessTest.c4Program self tmp)
  | ["c5", tmp, self] => ProcessTest.finish "c5" (← ProcessTest.c5Program self tmp)
  | ["c6", _tmp, self] => ProcessTest.runCarrierScenario "c6" (ProcessTest.c6Program self)
  | ["c7", _tmp, self] => ProcessTest.runCarrierScenario "c7" (ProcessTest.c7Program self)
  | ["c8", tmp, self] => ProcessTest.finish "c8" (← ProcessTest.c8Program self tmp)
  | ["c9", tmp, self] => ProcessTest.finish "c9" (← ProcessTest.c9Program self tmp)
  | ["p1", _tmp, self] => ProcessTest.finish "p1" (← ProcessTest.p1Mode self)
  | ["p1b", _tmp, self] => ProcessTest.finish "p1b" (← ProcessTest.p1bMode self)
  | ["p1c", tmp, self] => ProcessTest.finish "p1c" (← ProcessTest.p1cMode self tmp)
  | ["p2", tmp, self] => ProcessTest.finish "p2" (← ProcessTest.p2Program self tmp)
  | ["p2b", tmp, self] => ProcessTest.finish "p2b" (← ProcessTest.p2bMode self tmp)
  | ["pp3", tmp, self] => ProcessTest.finish "pp3" (← ProcessTest.pp3Mode self tmp)
  | ["pp4", tmp, self] => ProcessTest.finish "pp4" (← ProcessTest.pp4Mode self tmp)
  | ["ss1", tmp, self] => ProcessTest.finish "ss1" (← ProcessTest.ss1Mode self tmp)
  | ["ss2", tmp, self] => ProcessTest.finish "ss2" (← ProcessTest.ss2Mode self tmp)
  | ["ss3", tmp, self] => ProcessTest.finish "ss3" (← ProcessTest.ss3Mode self tmp)
  | ["ss4", tmp, self] => ProcessTest.finish "ss4" (← ProcessTest.ss4Mode self tmp)
  | ["sf1", _tmp, self, fd] => ProcessTest.finish "sf1" (← ProcessTest.sf1Mode self fd)
  | ["sf2", _tmp, self, fd] => ProcessTest.finish "sf2" (← ProcessTest.sf2Mode self fd)
  | ["sf3", _tmp, self, fd] => ProcessTest.finish "sf3" (← ProcessTest.sf3Mode self fd)
  | _ =>
      IO.eprintln
        "processTest: usage: processTest c1|c2|c3|c4|c5|c6|c7|c8|c9|p1|p1b|p1c|p2|p2b|pp3|pp4|ss1|ss2|ss3|ss4 <report-dir> <self>; processTest sf1|sf2|sf3 <report-dir> <self> <fd>"
      return 2

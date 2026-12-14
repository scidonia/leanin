module

import LeanIn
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
* `child env <report> <key>...` — write one `env|<key>|<1|0>|<value>` line per key to the report file, reading
  each value from the child's own environment.

Driver records, one line each and flushed:

* `process|spawn|route=<route>|case=<label>|result=ok|pid=<decimal>`;
* `process|spawn|route=<route>|case=<label>|result=spawnFailed|status=<decimal>|name=<text>`;
* `process|spawn|route=<route>|case=<label>|result=refused` (an invalid environment entry; no `pid`);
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
      let stdinC := LeanIn.Net.Process.stdin p
      let stdoutC := LeanIn.Net.Process.stdout p
      let stderrC := LeanIn.Net.Process.stderr p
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
      let stdinC := LeanIn.Net.Process.stdin p
      let stdoutC := LeanIn.Net.Process.stdout p
      let stderrC := LeanIn.Net.Process.stderr p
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

end ProcessTest

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["child", "exit", status] => ProcessTest.childExit status
  | ["child", "block", fifo] => ProcessTest.childBlock fifo
  | ["child", "echo"] => ProcessTest.childEcho
  | "child" :: "env" :: report :: keys => ProcessTest.childEnvReport report keys
  | ["c1", tmp, self] => ProcessTest.finish "c1" (← ProcessTest.c1Program self tmp)
  | ["c2", _tmp, self] => ProcessTest.runCarrierScenario "c2" (ProcessTest.c2Program self)
  | ["c3", _tmp, self] => ProcessTest.runCarrierScenario "c3" (ProcessTest.c3Program self)
  | ["c4", tmp, self] => ProcessTest.finish "c4" (← ProcessTest.c4Program self tmp)
  | ["c5", tmp, self] => ProcessTest.finish "c5" (← ProcessTest.c5Program self tmp)
  | ["c6", _tmp, self] => ProcessTest.runCarrierScenario "c6" (ProcessTest.c6Program self)
  | ["c7", _tmp, self] => ProcessTest.runCarrierScenario "c7" (ProcessTest.c7Program self)
  | ["c9", tmp, self] => ProcessTest.finish "c9" (← ProcessTest.c9Program self tmp)
  | _ =>
      IO.eprintln "processTest: usage: processTest c1|c2|c3|c4|c5|c6|c7|c9 <report-dir> <self>"
      return 2

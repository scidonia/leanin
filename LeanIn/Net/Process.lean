module

public import LeanIn.Runtime.Io
import LeanIn.Async

public section
/-!
# Child processes

`LeanIn.Net.Process` launches a real child process on the calling carrier's own libuv loop, or on the default
context when the calling thread owns no loop, and exposes its termination and its three standard channels.
The launch, the wait and the kill are asynchronous: the loop's own thread performs the native calls, and a
committed step yields until the loop reports the result.

A successful launch is a `Process`, an opaque handle. `pid` reports the child's decimal pid, `wait` awaits one
`Termination` (`exited` with the child's own status, or `signalled` with the signal number), and `kill` delivers
a signal to a live child. `stdin`, `stdout` and `stderr` are pure accessors returning `some` for a managed pipe
end and `none` for a caller-owned inherited descriptor; pair a `some` with `LeanIn.Net.Pipe.connectedStream` to
read and write bytes through the existing pipe path, exactly as any other adopted end. `spawn`'s stdio ends each
optionally carry a caller-owned fd (`stdinFd`/`stdoutFd`/`stderrFd`, `none` = the managed pipe); the runtime
never closes a caller-owned fd.

The environment is explicit:

* `env := none` inherits the parent's environment;
* `env := some pairs` supplies exactly those entries as the child's environment, with no merge against the
  parent, and a key that appears more than once resolves to its last value;
* a NUL byte in `file`, any `args` element, `cwd`, or an environment key or value, or `=` in an environment
  key, is refused locally with the typed `.refused` result before any native submission, because a C string would truncate it silently.

Executable lookup follows the environment passed to `uv_spawn`: supplied `env` sets the child's environment
(including any `PATH` it contains), while `env := none` inherits the parent. An absolute `file` avoids PATH search.
A failed launch produces no public `Process` handle: `.spawnFailed` carries libuv's status and the requested
executable's name and is distinct from any termination result; a rare post-fork failure leaves a partial child
the runtime `SIGKILL`-attempts and tracks until reaped.

A pinned launch (`spawnPinned`) requires the calling step's owner-route capability: the step must carry the
owner's settlement capability and a current firing identity that names that same lane, and the thread must own
a carrier loop, because a pinned spawn has no default context. A step without that capability, a mismatched
identity, or a thread with no carrier loop is refused locally before any loop work or native submission with a
`Process.spawnPinned: ...` refusal. The launch is submitted on the caller's own carrier loop, its parked
settlement is the owner-keyed one-shot registration, and its termination wake lands on the owner lane; `kill`
stays on the shared route and still names the child by its generation-bearing identity. The returned process's
three stdio ends are constructed on the pinned owner route, carry the owner identity record, and have their
delivery routes published before the handle is returned; an awaited operation on such an end is refused with
the established owner error when the calling step's current firing identity is not that owner lane, while a
connection with no owner record (every unpinned connection) is unchanged. Cancellation semantics are the same
on both routes: a launch cancelled before the delivery claim stays cleanup-only, `SIGKILL`-attempted and
tracked until reap; from the instant the delivery claim returns true with the completed-settlement reservation
held, a later cancellation loses and the caller receives the handle; a cancellation that finalizes before the
claim returns true leaves any live child cleanup-owned and the caller sees cancellation; and cancelling
operations on an already-returned `Process` does not signal its child.

A loop that still owns a live child refuses `CarrierLoop.shutdownAndFree` and `Runtime.Io.stop` with a retryable
error naming the child's pid, before that loop's table stops or clears anything; `Runtime.Io.stop` guards and
aborts the default context before it aborts each registered carrier loop, and each table's guard refuses on its
own table alone, so a refusing loop's table is left unstopped while the default context's completed stage and
earlier carrier loops' aborts remain in effect. A caller-owned child is killed and awaited before retry, while a
cleanup-only child refuses with retry-after-reap; the runtime never blocks waiting for a child, and
cancellation of operations on an already-returned `Process` does not signal that child; a native-success spawn
cancelled before the delivery claim stays cleanup-only, `SIGKILL`-attempted and tracked until reap; from the
instant the delivery claim returns true with the completed-settlement reservation held, a later cancellation
loses and the caller receives the handle; a cancellation that finalizes before the claim returns true leaves
any live child cleanup-owned and the caller sees cancellation; callers kill returned children explicitly.

`withSpawn` and `withSpawnPinned` are the scoped forms: the launch runs on an internal task with its own
token, and on every exit path of the body — a normal return, an `EAsync` channel-value error, and task
cancellation — the bracket kills the delivered child with signal 9 and awaits its reap before it returns. The
teardown finalizer is a compiled `async def` machine (`reapMachine`) dispatched from the bracket's counted
cleanup through `LeanIn.Task.Async.finallyWith` with the ordinary-completion failure sink
`some (fun _ e => .error e)`: an ordinary-completion teardown failure settles the bracket's outer `EAsync`
`Except IO.Error` result with `.error e`, winning over the body's value and over a body channel error, while a
body channel error is preserved unchanged when the teardown succeeded; on cancellation the counted-cleanup path
is unchanged, so the handle keeps the cancellation value and a finalizer failure is published on the
cleanup-result channel. A failed launch is
delivered as the typed `SpawnError` value on the success channel, and a kill refusal carrying the documented
already-terminated ESRCH render is tolerated while the reap still completes through the retained termination
result. `Runtime.Scope.cancelNow` and a VM abort on their own dispatch no teardown; a raw IO-lift step-`throw`
in the hand-written body is outside the guarantee (`Async.finallyWith` runs `body.step` unguarded), and the compiled awaited-item guard for non-pinned compiled machines does not change this bracket guarantee; pinned `PinnedConnRoute.awaitOp`, direct public `LeanIn.Async.awaitOp`, generic hand-written `Task.Async.spawn` (no failure-valued result) and foreign-context inline-callback limits remain unchanged. -/

namespace LeanIn.Net.Process

/-- Why a launch did not produce a public `Process` handle. `spawnFailed` is a `uv_spawn` error with libuv's
status and the requested executable (a rare post-fork partial child is SIGKILL-attempted and tracked until reaped); `refused` is a local pre-child refusal. -/
abbrev SpawnError := LeanIn.Runtime.ProcessSpawnError

/-- How a child process ended: a normal exit with its own status, or a signal termination with the signal
number. The two are distinct values. -/
abbrev Termination := LeanIn.Runtime.ProcessTermination

/-- A launched child process. The representation is private to the runtime: this module exposes the pid, the
stdio ends (a managed pipe connection, or `none` for a caller-owned inherited descriptor), `wait` and `kill`,
and nothing that could construct or corrupt a handle. -/
abbrev Process := LeanIn.Runtime.ProcessHandle

/-- Capture a typed runtime failure as a value on the launch's own channel. A local loop or registration
failure is `.refused`; only a native `uv_spawn` failure is `.spawnFailed`. -/
private def captureLaunch {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync LeanIn.Runtime.ProcessSpawnError (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- NUL, the byte a C string cannot carry. -/
private def nulByte : Char := Char.ofNat 0

/-- Whether a string contains a NUL byte. -/
private def hasNul (s : String) : Bool := s.toList.any (fun c => c == nulByte)

/-- Whether a string contains the `=` that separates an environment entry. -/
private def hasEquals (s : String) : Bool := s.toList.any (fun c => c == '=')

/-- The first reason the supplied environment cannot be marshalled, or `none` when it can. The check is local
and runs before any native submission or loop work. -/
private def envProblem (what : String) (env : Option (Array (String × String))) : Option String :=
  match env with
  | none => none
  | some pairs =>
      match pairs.toList.find? (fun (key, value) => hasNul key || hasNul value || hasEquals key) with
      | none => none
      | some (key, value) =>
          if hasNul key then
            some s!"{what}: an environment key contains a NUL byte"
          else if hasNul value then
            some s!"{what}: an environment value contains a NUL byte"
          else
            some s!"{what}: an environment key contains '='"

/-- The first reason `what` cannot marshal its inputs, or `none` when they are valid. A NUL byte in `file`,
any argument, `cwd`, or an environment key or value, or `=` in an environment key, is refused locally before
any loop or native submission. -/
private def spawnProblem (what : String) (file : String) (args : Array String) (cwd : String)
    (env : Option (Array (String × String))) : Option String :=
  if hasNul file then
    some s!"{what}: the executable path contains a NUL byte"
  else if args.toList.any hasNul then
    some s!"{what}: an argument contains a NUL byte"
  else if hasNul cwd then
    some s!"{what}: the working directory contains a NUL byte"
  else
    envProblem what env

/-- The first supplied descriptor that cannot fit the ABI's signed 32-bit descriptor, naming the option. A
value at or above `2^31` would truncate rather than name a descriptor; whether a well-formed descriptor is open
is the kernel's answer, reported natively as `.spawnFailed`. -/
private def fdProblem (what name : String) : Option Nat → Option String
  | none => none
  | some fd =>
      if fd ≥ 2^31 then
        some s!"{what}: {name} {fd} is outside the descriptor range (< 2^31)"
      else
        none

/-- The first stdio descriptor option the ABI cannot carry, in option order. -/
private def stdioFdProblem (what : String) (stdinFd stdoutFd stderrFd : Option Nat) : Option String :=
  match fdProblem what "stdinFd" stdinFd with
  | some message => some message
  | none =>
      match fdProblem what "stdoutFd" stdoutFd with
      | some message => some message
      | none => fdProblem what "stderrFd" stderrFd

/-- Encode `some pairs` as the exact child environment, keeping the last value of a repeated key. The
duplicate is removed rather than forwarded: libuv passes the vector straight to the child, and a typical
lookup returns the first entry, which would make the contract's last-wins rule false at the child. -/
private def encodeEnv (pairs : Array (String × String)) : Array String :=
  let (_, out) := pairs.toList.reverse.foldl
    (fun (state : List String × List String) (pair : String × String) =>
      let (seen, out) := state
      let (key, value) := pair
      if seen.contains key then (seen, out)
      else (key :: seen, (key ++ "=" ++ value) :: out))
    ([], [])
  out.reverse.toArray

/-- **Launch a child process asynchronously.** `file` is the executable, `args` the arguments after its name,
`cwd` the working directory (the empty string inherits the parent's), `env` the child environment as above, and
`stdinFd`/`stdoutFd`/`stderrFd` each optionally name a caller-owned descriptor wired to that standard channel;
`none` keeps the managed pipe, byte-for-byte the established behavior. A caller-owned descriptor is never closed
by the runtime: the child receives a dup and the parent keeps ownership on every path. A supplied descriptor at
or above `2^31` is refused locally, naming the option. A NUL byte in `file`, any argument, `cwd`, or an
environment key or value, or `=` in an environment key, is refused locally before any loop or native submission.
A well-formed descriptor that is not open fails natively as `.spawnFailed` carrying libuv's status. The launch
is submitted to the calling carrier's loop, or the default context when the thread owns no loop; the call yields
until that loop reports the launch's outcome, so a live child never blocks the caller.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
public def spawn (file : String) (args : Array String := #[]) (cwd : String := "")
    (env : Option (Array (String × String)) := none)
    (stdinFd stdoutFd stderrFd : Option Nat := none) :
    LeanIn.Task.EAsync SpawnError Process := do
  match spawnProblem "Process.spawn" file args cwd env with
  | some message => throw (.refused message)
  | none =>
      match stdioFdProblem "Process.spawn" stdinFd stdoutFd stderrFd with
      | some message => throw (.refused message)
      | none =>
          let encoded := env.map encodeEnv
          match ← captureLaunch
              (LeanIn.Runtime.Io.processSpawn file args cwd encoded stdinFd stdoutFd stderrFd) with
          | .error e => throw (.refused (toString e))
          | .ok (.error (status, name)) => throw (.spawnFailed status name)
          | .ok (.ok handle) => pure handle

/-- **Launch a child process pinned to the calling step's owner route.** The parameter shape is `spawn`'s
original four parameters without the stdio fd options (a pinned spawn keeps its three pipe-backed ends and
passes all-`none` to the runtime), and the local NUL and `=` validation are `spawn`'s, so a malformed input is
the same `.refused` before any loop work and a libuv launch failure is the same `.spawnFailed` carrying the
status and executable name.

The launch requires the calling step's owner-route capability: the step must carry the owner's settlement
capability and a current firing identity naming that lane, and its carrier loop must be the thread's own loop
(a pinned spawn has no default context). A missing capability, a mismatched identity, or a thread with no
carrier loop is refused locally with a `Process.spawnPinned: ...` message, before any native submission. The
launch is submitted on the calling carrier's loop, its completion and its termination wake are delivered on
the owner lane, and the returned process's three stdio ends have their pinned delivery routes published before
the handle is returned and refuse an awaited operation attempted off that owner lane with the established owner
error. `wait` wakes on the owner lane; `kill` stays on the shared route. Cancellation shares the unpinned
commit-point semantics: a launch cancelled before the delivery claim stays cleanup-only, `SIGKILL`-attempted
and tracked until reap; from the instant the delivery claim returns true with the completed-settlement
reservation held, a later cancellation loses and the caller receives the handle; a cancellation that
finalizes before the claim returns true leaves any live child cleanup-owned and the caller sees cancellation;
and cancelling a returned handle's operations never signals the child.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
public def spawnPinned (file : String) (args : Array String := #[]) (cwd : String := "")
    (env : Option (Array (String × String)) := none) :
    LeanIn.Task.EAsync SpawnError Process := do
  match spawnProblem "Process.spawnPinned" file args cwd env with
  | some message => throw (.refused message)
  | none =>
      let encoded := env.map encodeEnv
      match ← captureLaunch (LeanIn.Runtime.Io.processSpawnPinned file args cwd encoded) with
      | .error e => throw (.refused (toString e))
      | .ok (.error (status, name)) => throw (.spawnFailed status name)
      | .ok (.ok handle) => pure handle

/-- **Await a child's termination.** The result is the distinct `exited`/`signalled` variant; an already exited
child still resolves, because the termination cell is created with the launch and the loop's exit event fills
it.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
public def wait (process : Process) : LeanIn.Task.EAsync IO.Error Termination :=
  LeanIn.Runtime.Io.processWait process

/-- **Deliver a signal to a live child.** `signal` defaults to `9` (SIGKILL). The child is named by its
generation-bearing identity, so an exited or closing child is refused instead of a possibly reused pid being
signalled.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
public def kill (process : Process) (signal : Nat := 9) : LeanIn.Task.EAsync IO.Error Unit := do
  if signal == 0 || signal > 64 then
    throw (.userError s!"Process.kill: signal {signal} is outside the supported 1..64 range")
  LeanIn.Runtime.Io.processKill process signal.toUInt32

/-- The value an internal launch task settles with: the launch's outer `IO.Error` channel around its typed
`SpawnError` result. -/
private abbrev LaunchValue := Except IO.Error (Except SpawnError Process)

/-- Carry a launch whose channel is `SpawnError` as an inner-`Except` value on an `IO.Error` channel. -/
private def captureSpawn {α : Type} (a : LeanIn.Task.EAsync SpawnError α) :
    LeanIn.Task.EAsync IO.Error (Except SpawnError α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- Await a plain join cell asynchronously. -/
private def awaitJoinCell {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => do
    match ← LeanIn.Task.Join.value? j with
    | some v => k v ctx
    | none => LeanIn.Task.Join.onReady j ctx k⟩

/-- The documented prefix of the kill refusal for a child that has already exited or been reaped. The numeric
libuv status that follows it is platform-rendered. -/
private def alreadyTerminated (e : IO.Error) : Bool :=
  (toString e).startsWith "signalling a child process failed: ESRCH"

/-- Kill a delivered child with SIGKILL and await its reap. A kill refusal carrying the documented
already-terminated render is tolerated and the reap still waits on the retained termination result; any other
kill failure skips the wait and fails the teardown. -/
private def teardownProcess (p : Process) : LeanIn.Task.EAsync IO.Error Unit := do
  let killOutcome : Except IO.Error Unit ←
    try
      LeanIn.Net.Process.kill p 9
      pure (.ok ())
    catch e =>
      if alreadyTerminated e then pure (.ok ())
      else pure (.error e)
  match killOutcome with
  | .error e => throw e
  | .ok () =>
      let _ ← LeanIn.Net.Process.wait p
      pure ()

/-- The launch task's body: run the launch on the internal task's fresh token, publish a delivered handle to
`slot` before completing, and return the launch outcome as the task's value. -/
private def launchAct (slot : IO.Ref (Option Process))
    (launch : LeanIn.Task.EAsync IO.Error (Except SpawnError Process)) :
    LeanIn.Task.Async LaunchValue :=
  ⟨fun k ctx => launch.step (fun r ctx' => do
      match r with
      | .ok (.ok p) => slot.set (some p)
      | _ => pure ()
      k r ctx') ctx⟩

/-- The sentinel value an internal launch task settles with when its token is cancelled. -/
private def cancelledLaunch : LaunchValue :=
  .error (.userError "Process.withSpawn: the internal launch was cancelled")

/-- Run the body on the caller's token after the internal launch task settles. The publication cell is resolved
before the first suspension so a finalizer started concurrently can always await the internal task. -/
private def bracketBody {α : Type} (slot : IO.Ref (Option Process))
    (pubCell : LeanIn.Task.Join (Option (LeanIn.Task.Task LaunchValue)))
    (launch : LeanIn.Task.EAsync IO.Error (Except SpawnError Process))
    (body : Process → LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync IO.Error (Except SpawnError α) := do
  let t ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (launchAct slot launch))
  let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
  let _ ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve pubCell push (some t)))
  let v ← LeanIn.Task.Async.await t
  match v with
  | .ok p =>
      let r ← body p
      pure (.ok r)
  | .error sp => pure (.error sp)

/-- The compiled finalizer machine: await the published internal task, cancel its token on the captured shared
route, await its settlement, and tear down only the handle the launch delivered into the slot. -/
private async def reapMachine (c : Unit) (slot : IO.Ref (Option Process))
    (pubCell : LeanIn.Task.Join (Option (LeanIn.Task.Task LaunchValue)))
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit := do
  let _unit : Unit := c
  let published : Option (LeanIn.Task.Task LaunchValue) :=
    await (LeanIn.Async.awaitOp push (awaitJoinCell pubCell))
  match published with
  | none => return ()
  | some publishedTask =>
      let activeTask : LeanIn.Task.Task LaunchValue := publishedTask
      let _cancelled : Unit :=
        await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO
            (LeanIn.Task.Task.cancel activeTask push cancelledLaunch)))
      let _settled : LaunchValue :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.await activeTask))
      let delivered : Option Process :=
        await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO slot.get))
      match delivered with
      | none => return ()
      | some p =>
          let deliveredProcess : Process := p
          let outcome : Except IO.Error Unit :=
            await (LeanIn.Async.awaitOp push (teardownProcess deliveredProcess))
          match outcome with
          | .ok () => return ()
          | .error e => throw e

/-- **Run `body` over a child process, killing and reaping the child on every exit path.** The launch runs on an
internal task with its own token, so a cancelled caller cannot lose its cancellation claim to the launch's
completed-settlement reservation; the caller's token stays cancellable throughout the body. The body receives
the delivered handle and runs on the caller's token.

On ordinary completion the finalizer runs before the value is delivered; a teardown failure is delivered
through the ordinary-completion failure sink as the outer `EAsync` `Except IO.Error` `.error e` value, winning
over the body's value and over a body channel error, while a body channel error is preserved unchanged when the
teardown succeeded. Cancelling the enclosing task mid-body runs the finalizer exactly once through the
settlement protocol and the cell settles with the cancellation value only after the teardown is accounted; the
cancellation path's cleanup-result channel keeps a finalizer failure without replacing the cancellation value. A failed
launch is delivered as the typed `SpawnError` value on the success channel: `withSpawn` returns `EAsync IO.Error (Except SpawnError α)`. The
covered failure shapes are `EAsync` channel-value errors and task cancellation; a raw IO-lift step-`throw` in
the hand-written body is outside the guarantee because `LeanIn.Task.Async.finallyWith` runs `body.step` with no
exception handler, so the finalizer would not run. The compiled awaited-item guard for non-pinned compiled machines does not change this hand-written bracket guarantee; pinned `PinnedConnRoute.awaitOp` raw-throw propagation, direct public `LeanIn.Async.awaitOp`, generic hand-written `Task.Async.spawn` (no failure-valued result, no fabricated default or handle representation) and foreign-context inline-callback limits remain unchanged.

The teardown kills with signal 9 and awaits the reap; a kill refusal carrying the documented already-terminated
render (`signalling a child process failed: ESRCH`) is tolerated and the reap still completes through the
retained termination result. `Runtime.Scope.cancelNow` and a VM abort on their own flip the token flag only and
dispatch no finalizer, so they are outside the guarantee.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
public def withSpawn (file : String) (args : Array String := #[]) (cwd : String := "")
    (env : Option (Array (String × String)) := none)
    (stdinFd stdoutFd stderrFd : Option Nat := none)
    (body : Process → LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync IO.Error (Except SpawnError α) :=
  ⟨fun k ctx => do
    let slot ← IO.mkRef (none : Option Process)
    let pubCell ← LeanIn.Task.Join.new
      (α := Option (LeanIn.Task.Task LaunchValue))
    let launch := captureSpawn (spawn file args cwd env stdinFd stdoutFd stderrFd)
    let wrapped := LeanIn.Task.Async.finallyWith
      (bracketBody slot pubCell launch body)
      (fun handoff cleanupCtx _fresh =>
        reapMachine.runWithAbort () cleanupCtx.«local» slot pubCell cleanupCtx.resumeShared
          { done := fun () => handoff (.ok ()), fail := fun e => handoff (.error e) }
          (fun e => handoff (.error e)))
      (some (fun _ e => .error e))
    wrapped.step k ctx⟩

/-- **Run `body` over a child process launched pinned to the calling step's owner route.** The composition and
teardown are `withSpawn`'s, with the launch delegated to `spawnPinned`, so the pinned validation and its
`Process.spawnPinned: ...` refusals are inherited verbatim and the born-pinned stdio ends arrive on the
delivered handle. The internal launch task lands on the calling step's context route; on an executor whose
shift drains only the pinned lane, the bracket step must fire under a pinned-routed context so the launch task
is drained there. `kill` takes the shared route, so the finalizer can tear the child down from its non-owner
dispatch; a born-pinned wait wakes through the owner lane's pinned route recorded at launch when it parks, and
an already-retained terminal result resumes the waiter inline, so the teardown wait's wake lane is
scheduler-dependent. The same exit-path guarantees, typed launch failure, already-terminated tolerance, and
covered-failure boundaries as `withSpawn` apply, with an ordinary-completion teardown failure settling the outer `EAsync` `Except IO.Error` value as `.error e`, including the unguarded hand-written `Async.finallyWith` body and raw IO-lift step-`throw` boundary that the compiled awaited-item guard does not change; pinned `PinnedConnRoute.awaitOp`, direct public `LeanIn.Async.awaitOp`, generic hand-written `Task.Async.spawn` (no failure-valued result) and foreign-context inline-callback limits remain unchanged; `Runtime.Scope.cancelNow` and VM abort on their own dispatch
no finalizer.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
public def withSpawnPinned (file : String) (args : Array String := #[]) (cwd : String := "")
    (env : Option (Array (String × String)) := none)
    (body : Process → LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync IO.Error (Except SpawnError α) :=
  ⟨fun k ctx => do
    let slot ← IO.mkRef (none : Option Process)
    let pubCell ← LeanIn.Task.Join.new
      (α := Option (LeanIn.Task.Task LaunchValue))
    let launch := captureSpawn (spawnPinned file args cwd env)
    let wrapped := LeanIn.Task.Async.finallyWith
      (bracketBody slot pubCell launch body)
      (fun handoff cleanupCtx _fresh =>
        reapMachine.runWithAbort () cleanupCtx.«local» slot pubCell cleanupCtx.resumeShared
          { done := fun () => handoff (.ok ()), fail := fun e => handoff (.error e) }
          (fun e => handoff (.error e)))
      (some (fun _ e => .error e))
    wrapped.step k ctx⟩

/-- The child's decimal pid. -/
public def pid (process : Process) : UInt32 := LeanIn.Runtime.processPid process

/-- The child's stdin (the parent's write end), `some` for the managed pipe end and `none` for a caller-owned
inherited descriptor. Use `some` with `LeanIn.Net.Pipe.connectedStream`. -/
public def stdin (process : Process) : Option LeanIn.Runtime.Conn := LeanIn.Runtime.processStdin process

/-- The child's stdout (the parent's read end), `some` for the managed pipe end and `none` for a caller-owned
inherited descriptor. Use `some` with `LeanIn.Net.Pipe.connectedStream`. -/
public def stdout (process : Process) : Option LeanIn.Runtime.Conn := LeanIn.Runtime.processStdout process

/-- The child's stderr (the parent's read end), `some` for the managed pipe end and `none` for a caller-owned
inherited descriptor. Use `some` with `LeanIn.Net.Pipe.connectedStream`. -/
public def stderr (process : Process) : Option LeanIn.Runtime.Conn := LeanIn.Runtime.processStderr process

end LeanIn.Net.Process

end

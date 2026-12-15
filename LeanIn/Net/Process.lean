module

public import LeanIn.Runtime.Io

public section
/-!
# Child processes

`LeanIn.Net.Process` launches a real child process on the calling carrier's own libuv loop, or on the default
context when the calling thread owns no loop, and exposes its termination and its three standard channels.
The launch, the wait and the kill are asynchronous: the loop's own thread performs the native calls, and a
committed step yields until the loop reports the result.

A successful launch is a `Process`, an opaque handle. `pid` reports the child's decimal pid, `wait` awaits one
`Termination` (`exited` with the child's own status, or `signalled` with the signal number), and `kill` delivers
a signal to a live child. `stdin`, `stdout` and `stderr` are pure accessors to the child's three adopted
connections; pair them with `LeanIn.Net.Pipe.connectedStream` to read and write bytes through the existing pipe
path, exactly as for any other adopted end.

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
any live child cleanup-owned and the caller sees cancellation; callers kill returned children explicitly. -/

namespace LeanIn.Net.Process

/-- Why a launch did not produce a public `Process` handle. `spawnFailed` is a `uv_spawn` error with libuv's
status and the requested executable (a rare post-fork partial child is SIGKILL-attempted and tracked until reaped); `refused` is a local pre-child refusal. -/
abbrev SpawnError := LeanIn.Runtime.ProcessSpawnError

/-- How a child process ended: a normal exit with its own status, or a signal termination with the signal
number. The two are distinct values. -/
abbrev Termination := LeanIn.Runtime.ProcessTermination

/-- A launched child process. The representation is private to the runtime: this module exposes the pid, the
three stdio connections, `wait` and `kill`, and nothing that could construct or corrupt a handle. -/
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
`cwd` the working directory (the empty string inherits the parent's), and `env` the child environment as above.
A NUL byte in `file`, any argument, `cwd`, or an environment key or value, or `=` in an environment key, is
refused locally before any loop or native submission. The launch is submitted to the calling carrier's loop, or
the default context when the thread owns no loop; the call yields until that loop reports the launch's outcome,
so a live child never blocks the caller. -/
public def spawn (file : String) (args : Array String := #[]) (cwd : String := "")
    (env : Option (Array (String × String)) := none) :
    LeanIn.Task.EAsync SpawnError Process := do
  match spawnProblem "Process.spawn" file args cwd env with
  | some message => throw (.refused message)
  | none =>
      let encoded := env.map encodeEnv
      match ← captureLaunch (LeanIn.Runtime.Io.processSpawn file args cwd encoded) with
      | .error e => throw (.refused (toString e))
      | .ok (.error (status, name)) => throw (.spawnFailed status name)
      | .ok (.ok handle) => pure handle

/-- **Launch a child process pinned to the calling step's owner route.** The parameter shape and the local
NUL and `=` validation are `spawn`'s, so a malformed input is the same `.refused` before any loop work and a
libuv launch failure is the same `.spawnFailed` carrying the status and executable name.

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
and cancelling a returned handle's operations never signals the child. -/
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
it. -/
public def wait (process : Process) : LeanIn.Task.EAsync IO.Error Termination :=
  LeanIn.Runtime.Io.processWait process

/-- **Deliver a signal to a live child.** `signal` defaults to `9` (SIGKILL). The child is named by its
generation-bearing identity, so an exited or closing child is refused instead of a possibly reused pid being
signalled. -/
public def kill (process : Process) (signal : Nat := 9) : LeanIn.Task.EAsync IO.Error Unit := do
  if signal == 0 || signal > 64 then
    throw (.userError s!"Process.kill: signal {signal} is outside the supported 1..64 range")
  LeanIn.Runtime.Io.processKill process signal.toUInt32

/-- The child's decimal pid. -/
public def pid (process : Process) : UInt32 := LeanIn.Runtime.processPid process

/-- The child's stdin (the parent's write end). Use it with `LeanIn.Net.Pipe.connectedStream`. -/
public def stdin (process : Process) : LeanIn.Runtime.Conn := LeanIn.Runtime.processStdin process

/-- The child's stdout (the parent's read end). Use it with `LeanIn.Net.Pipe.connectedStream`. -/
public def stdout (process : Process) : LeanIn.Runtime.Conn := LeanIn.Runtime.processStdout process

/-- The child's stderr (the parent's read end). Use it with `LeanIn.Net.Pipe.connectedStream`. -/
public def stderr (process : Process) : LeanIn.Runtime.Conn := LeanIn.Runtime.processStderr process

end LeanIn.Net.Process

end

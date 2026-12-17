import LeanIn
import LeanIn.Net.Tcp

/-!
# C2/C3 — a released carrier loop through the public typed carrier

A standalone LeanIn application caller. C2 connects a typed TCP client to a resetting peer and a second typed
client to a holding peer inside one `Runtime.withCarrierLoop` loop, claims the second through `Tcp.claim` into a
`Runtime.Conn`, sends a small trigger on the first, waits on standard input for the fixture's barrier, and then
submits a 16 MiB typed write on that still-live-loop client. After the owning loop returns it issues the typed
write and read on the same first client and the raw runtime write on the claimed connection, then prints one
record.

C3 connects two typed clients on one owning loop, lets the loop exit, and races, on each client, one close
enqueued with `Runtime.Spawn.spawn` against a close of the other kind invoked directly in the same post-release
`Runtime.run` action, so the direct call leads and the queued follower joins.

Everything the caller observes comes from the public carrier surface: `Runtime.withCarrierLoop`, `Runtime.runOn`,
`Runtime.run`, `Runtime.Spawn.spawn`, `Tcp.connectAddr`, `Tcp.claim`, `Tcp.close`, `Tcp.transport.sendAll`,
`Tcp.transport.recv`, `Tcp.transport.close`, and `Runtime.Io.sendAll`. It reads no loop registry, no client field
and no transport structure. Every result is captured as a value so one observation cannot stop the others, and
each record field is bound to the operation it came from.
-/

namespace TcpReleasedLoopContract

/-- The transport channel's result as a word, so a record field names the exact result rather than a message it
might share with another result. -/
private def netWord : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

/-- The result word of a captured transport-channel outcome. -/
private def resultWord {α : Type} (r : Except LeanIn.Net.Error α) : String :=
  match r with
  | .ok _    => "ok"
  | .error e => netWord e

/-- The carrier detail of a captured transport-channel outcome, so an `.io` result can name the failure it
carried rather than only its constructor. -/
private def resultDetail {α : Type} (r : Except LeanIn.Net.Error α) : String :=
  match r with
  | .ok _ => "none"
  | .error e =>
      match e with
      | .io m => m
      | .connect m | .dns m => m
      | .deadline => "deadline"
      | .cancelled => "cancelled"
      | .busy => "busy"
      | .closed => "closed"

/-- The `IO.Error` constructor as a word: the raw runtime control binds the constructor, not only the message. -/
private def ioErrorWord : IO.Error → String
  | .userError _ => "userError"
  | _            => "otherError"

/-- The `IO.Error`'s own text. -/
private def ioErrorText : IO.Error → String
  | .userError m => m
  | e            => toString e

/-- The constructor word of a captured raw runtime outcome. -/
private def rawKind (r : Except IO.Error Unit) : String :=
  match r with
  | .ok ()   => "ok"
  | .error e => ioErrorWord e

/-- The text of a captured raw runtime outcome, or `none` when it succeeded. -/
private def rawText (r : Except IO.Error Unit) : String :=
  match r with
  | .ok ()   => "none"
  | .error e => ioErrorText e

/-- The refusal a raw runtime write has always reported for a connection whose owning loop is gone. The typed
carrier may re-classify it, but this operation's constructor and full text are the control. -/
private def legacyLoopRefusal : String := "Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop"

/-- The caller's raw-outcome detector: the captured raw result is exactly `IO.Error.userError` carrying the
legacy refusal text. It is computed from this run's actual raw outcome and emitted as the record's `rawIo`, so
the fixture can compare it with its own detector on the same result. -/
private def rawIo (r : Except IO.Error Unit) : String :=
  match r with
  | .error (.userError m) => if m == legacyLoopRefusal then "accept" else "reject"
  | _ => "reject"

/-- A transport-channel result as a value on the same channel, so one observation does not stop the next. -/
private def captureNet {α : Type} (a : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- The raw runtime channel's result as a value on the transport channel. -/
private def captureRuntime {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- C2's two connections: the reset socket used for the live trigger and the big write, and the claimed runtime
connection taken from the holding socket for the raw control. -/
private structure Clients where
  first : LeanIn.Net.Tcp.Client
  raw : LeanIn.Runtime.Conn

/-- C2's post-release observations, each captured from its own public operation. -/
private structure Released where
  write : Except LeanIn.Net.Error Unit
  read : Except LeanIn.Net.Error (Option ByteArray)
  raw : Except IO.Error Unit

/-- Establish the first client against the reset peer and the second against the holding peer in one owning loop,
claim the second into its public runtime connection, and send the small trigger that makes the reset peer close
abortively. -/
private def establish (resetPort holdingPort : UInt16) (trigger : ByteArray) :
    LeanIn.Task.EAsync LeanIn.Net.Error Clients := do
  let first ← LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback resetPort)
  let second ← LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback holdingPort)
  let raw ← LeanIn.Net.Tcp.claim second
  (LeanIn.Net.Tcp.transport).sendAll first #[trigger]
  return { first := first, raw := raw }

/-- The live-loop observation: one 16 MiB typed write on the first client while its owning loop is still live,
captured as a value. The reset peer has already closed abortively when the fixture forwards the barrier, so the
write is the carrier's own socket failure rather than the release refusal. -/
private def observeLive (first : LeanIn.Net.Tcp.Client) (big : ByteArray) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Except LeanIn.Net.Error Unit) :=
  captureNet ((LeanIn.Net.Tcp.transport).sendAll first #[big])

/-- The post-release observations: on the same first client the typed write and then the typed read, and on the
claimed runtime connection the raw runtime write. Each is captured independently. -/
private def observeReleased (clients : Clients) (chunk : ByteArray) :
    LeanIn.Task.EAsync LeanIn.Net.Error Released := do
  let write ← captureNet ((LeanIn.Net.Tcp.transport).sendAll clients.first #[chunk])
  let read ← captureNet ((LeanIn.Net.Tcp.transport).recv clients.first 64)
  let raw ← captureRuntime (LeanIn.Runtime.Io.sendAll clients.raw #[chunk])
  return { write := write, read := read, raw := raw }

/-- C2: the live-loop 16 MiB socket write after the reset barrier, then the typed write, the typed read and the raw
runtime write after the owning loop has been released. -/
def C2 (resetPort holdingPort : UInt16) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let trigger : ByteArray := "ping".toUTF8
  let big : ByteArray := ByteArray.mk (Array.replicate (16 * 1024 * 1024) (0x5A : UInt8))
  let observed : Except String (Clients × Except LeanIn.Net.Error Unit) ←
    LeanIn.Runtime.withCarrierLoop fun lp => do
      match ← LeanIn.Runtime.runOn lp e (establish resetPort holdingPort trigger) with
      | .error err =>
          return .error s!"the clients could not be established: {netWord err}"
      | .ok clients =>
          -- The fixture forwards `go` only after the reset peer's abortive close has returned.
          let stdin ← IO.getStdin
          let line ← stdin.getLine
          if line != "go\n" then
            return .error "the fixture barrier did not forward go on standard input"
          match ← LeanIn.Runtime.runOn lp e (observeLive clients.first big) with
          | .error err =>
              return .error s!"the live-loop write could not be observed: {netWord err}"
          | .ok live => return .ok (clients, live)
  match observed with
  | .error message =>
      IO.eprintln s!"C2 setup: {message}"
      return 2
  | .ok (clients, live) =>
      -- The owning loop is released now; every later operation on these handles has no loop to submit on.
      match ← LeanIn.Runtime.run e (observeReleased clients trigger) with
      | .error err =>
          IO.eprintln s!"C2 setup: the released observations could not be completed: {netWord err}"
          return 2
      | .ok released =>
          IO.println s!"C2|liveWrite={resultWord live}|liveDetail={resultDetail live}|releasedWrite={resultWord released.write}|releasedRead={resultWord released.read}|rawKind={rawKind released.raw}|rawMessage={rawText released.raw}|rawIo={rawIo released.raw}"
          return 0

/-- Trial 1's captured results: the ordinary close invoked directly and the typed close enqueued as its
follower. -/
private structure OrdinaryFirst where
  leader : Except IO.Error Unit
  follower : Except LeanIn.Net.Error Unit

/-- Trial 2's captured results: the typed close invoked directly and the ordinary close enqueued as its
follower. -/
private structure TypedFirst where
  leader : Except LeanIn.Net.Error Unit
  follower : Except IO.Error Unit

/-- Trial 1 on a released-loop client: enqueue a typed follower, then invoke the ordinary close directly in the
same action, so the direct call leads the attempt and the queued follower joins it. -/
private def ordinaryFirstTrial {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (c : LeanIn.Net.Tcp.Client) : IO (Except LeanIn.Net.Error OrdinaryFirst) :=
  LeanIn.Runtime.run e ⟨fun k ctx =>
    (LeanIn.Task.Async.ofIO
      (LeanIn.Runtime.Spawn.spawn e LeanIn.Runtime.Priority.normal
        ((LeanIn.Net.Tcp.transport).close c))).step (fun follower ctx0 =>
      (LeanIn.Net.Tcp.close c).step (fun leader ctx1 =>
        (LeanIn.Task.Async.await follower).step (fun followerResult ctx2 =>
          k (.ok { leader := leader, follower := followerResult }) ctx2) ctx1) ctx0) ctx⟩

/-- Trial 2 on a second released-loop client: enqueue an ordinary follower, then invoke the typed close
directly in the same action, so the direct call leads the attempt and the queued follower joins it. -/
private def typedFirstTrial {cap : Nat} (e : LeanIn.Runtime.Executor cap)
    (c : LeanIn.Net.Tcp.Client) : IO (Except LeanIn.Net.Error TypedFirst) :=
  LeanIn.Runtime.run e ⟨fun k ctx =>
    (LeanIn.Task.Async.ofIO
      (LeanIn.Runtime.Spawn.spawn e LeanIn.Runtime.Priority.normal
        (LeanIn.Net.Tcp.close c))).step (fun follower ctx0 =>
      ((LeanIn.Net.Tcp.transport).close c).step (fun leader ctx1 =>
        (LeanIn.Task.Async.await follower).step (fun followerResult ctx2 =>
          k (.ok { leader := leader, follower := followerResult }) ctx2) ctx1) ctx0) ctx⟩

/-- C3: two typed clients connected on one owning loop, whose loop then exits; on each fresh client one close is
enqueued as a follower and a close of the other kind is invoked directly as the leader. -/
def C3 (holdingPort : UInt16) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let connected :
      Except LeanIn.Net.Error
        (Except LeanIn.Net.Error LeanIn.Net.Tcp.Client ×
         Except LeanIn.Net.Error LeanIn.Net.Tcp.Client) ←
    LeanIn.Runtime.withCarrierLoop fun lp =>
      LeanIn.Runtime.runOn lp e ⟨fun k ctx =>
        (LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback holdingPort)).step
          (fun ordinary ctx1 =>
            (LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback holdingPort)).step
              (fun typed ctx1' => k (.ok (ordinary, typed)) ctx1') ctx1) ctx⟩
  match connected with
  | .error err =>
      IO.eprintln s!"C3 setup: the clients could not be connected: {netWord err}"
      return 2
  | .ok (ordinaryConnect, typedConnect) =>
      match ordinaryConnect, typedConnect with
      | .ok ordinaryClient, .ok typedClient =>
          match ← ordinaryFirstTrial e ordinaryClient with
          | .error err =>
              IO.eprintln s!"C3 setup: the ordinary-first trial could not be run: {netWord err}"
              return 2
          | .ok first =>
              let ordinaryJoins ← LeanIn.Net.Tcp.closeJoins ordinaryClient
              let ordinaryAttempts ← LeanIn.Net.Tcp.closeAttemptCount ordinaryClient
              match ← typedFirstTrial e typedClient with
              | .error err =>
                  IO.eprintln s!"C3 setup: the typed-first trial could not be run: {netWord err}"
                  return 2
              | .ok second =>
                  let typedJoins ← LeanIn.Net.Tcp.closeJoins typedClient
                  let typedAttempts ← LeanIn.Net.Tcp.closeAttemptCount typedClient
                  IO.println s!"C3|ordinaryConnect={resultWord ordinaryConnect}|ordinaryLeaderKind={rawKind first.leader}|ordinaryLeaderMessage={rawText first.leader}|typedFollower={resultWord first.follower}|ordinaryFirstJoins={ordinaryJoins}|ordinaryFirstAttempts={ordinaryAttempts}|typedConnect={resultWord typedConnect}|typedLeader={resultWord second.leader}|ordinaryFollowerKind={rawKind second.follower}|ordinaryFollowerMessage={rawText second.follower}|typedFirstJoins={typedJoins}|typedFirstAttempts={typedAttempts}"
                  return 0
      | _, _ =>
          IO.eprintln s!"C3 setup: a client could not be connected: ordinary={resultWord ordinaryConnect} typed={resultWord typedConnect}"
          return 2

/-- Dispatch one scenario per invocation, as the shell fixture names it. -/
def run (args : List String) : IO UInt32 := do
  match args with
  | "C2" :: reset :: holding :: _ =>
      match reset.toNat?, holding.toNat? with
      | some resetPort, some holdingPort => C2 resetPort.toUInt16 holdingPort.toUInt16
      | _, _ =>
          IO.eprintln "C2 requires a reset-peer port and a holding-peer port"
          return 2
  | "C3" :: holding :: _ =>
      match holding.toNat? with
      | some holdingPort => C3 holdingPort.toUInt16
      | none =>
          IO.eprintln "C3 requires a holding-peer port"
          return 2
  | _ =>
      IO.eprintln "usage: tcp-released-loop-contract C2 <reset-port> <holding-port> | C3 <holding-port>"
      return 2

end TcpReleasedLoopContract

def main (args : List String) : IO UInt32 :=
  TcpReleasedLoopContract.run args

module

public import LeanIn.Runtime.Io
public import LeanIn.Task.Error

public section
/-!
# UDP datagram sockets

This is the shared datagram core: a runtime-allocated `Client` bound to one endpoint, `sendTo` to a target
endpoint, and `recvFrom maxSize` reading at most one datagram bounded by the caller's `maxSize`. The
completion reports the payload's first `maxSize` bytes, the sender's source address, the sender's actual
datagram size and whether the datagram exceeded `maxSize`; bytes are never dropped silently.

Datagram semantics are the kernel's: there is no reliability, ordering or deduplication promise here. An
armed receive is settled by `close` as `none`, and `none` is also the accepted socket's terminal answer when
its owning loop is gone; after a closed handle has been closed, every operation fails loudly with an error
naming the operation and the closed state. One receive is admitted at a time; a concurrent receive is refused
with a busy error.

A `Client` is an opaque wrapper: its representation is private, so a caller cannot forge a handle or read the
shim identity and lifecycle state it carries.
-/

namespace LeanIn.Net.Udp

/-- The failing-async idiom the transport modules share: `IO.Error` rides in the value. -/
abbrev Async (α : Type) := Task.EAsync IO.Error α

/-- One received datagram: the payload bounded by the requested `maxSize`, the sender's source endpoint, the
sender's actual datagram size, and whether the datagram exceeded `maxSize`. -/
structure RecvFrom where
  payload : ByteArray
  source : Std.Net.SocketAddress
  datagramSize : Nat
  truncated : Bool

/-- Mutable lifecycle state behind one client: whether `close` has started, and whether a receive is admitted. -/
private structure ClientState where
  closed : Bool := false
  recvBusy : Bool := false

private structure ClientImpl where
  /-- The runtime datagram endpoint (shim identity, owning loop and bound address). -/
  sock : Runtime.Io.UdpSocket
  /-- The handle's lifecycle state, shared by copies of the same client. -/
  state : Std.Mutex ClientState

namespace Client

/-- The operations behind a client, kept in a private spec so the public handle has no eliminator: a caller
can hold it and hand it back to the operations below but cannot reach the shim identity or lifecycle state. -/
private structure Spec where
  ty : Type
  ofImpl : ClientImpl → ty
  toImpl : ty → ClientImpl

private def specImpl : Spec where
  ty := ClientImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end Client

/-- **A bound UDP datagram client.** The representation is private, so a caller can neither construct one nor
pattern-match it; `open` creates one and the operations below are its surface. -/
def Client : Type := (Client.spec).ty

private def Client.ofImpl (c : ClientImpl) : Client := (Client.spec).ofImpl c
private def Client.toImpl (c : Client) : ClientImpl := (Client.spec).toImpl c

/-- The loud refusal of an operation on a closed handle: it names the operation and the closed state. -/
private def closedError (op : String) : IO.Error :=
  .userError s!"Udp.Client: {op}: the socket is closed"

/-- The typed refusal of a second concurrent receive. -/
private def busyError : IO.Error :=
  .userError "Udp.Client: a receive is already in progress"

/-- Whether a runtime failure is the owning loop's terminal state rather than a failed operation: the loop was
released, stopped, or aborted the parked operation. `recvFrom` reports that terminal state as `none`. -/
private def udpTerminal (e : IO.Error) : Bool :=
  Runtime.Io.isLoopGone e ||
    match e with
    | .userError m =>
        m == "Io: the libuv loop has been stopped" ||
        m == "Io: the loop aborted an operation that was parked"
    | _ => false

/-- Run an operation only while the handle is open, refusing with the operation's closed voice otherwise. -/
private def guardOpen {α : Type} (impl : ClientImpl) (op : String) (run : Unit → Async α) : Async α :=
  ⟨fun k ctx => do
    let closed ← impl.state.atomically do pure (← get).closed
    if closed then k (.error (closedError op)) ctx
    else (run ()).step k ctx⟩

/-- **Open a UDP datagram client** bound to `addr`. The runtime allocates the handle; a failed bind is an
`IO.Error` naming the native cause. -/
def «open» (addr : Std.Net.SocketAddress) : Async Client := do
  let sock ← Runtime.Io.udpBind addr
  let state ← monadLift (Std.Mutex.new ({} : ClientState) : IO (Std.Mutex ClientState))
  return Client.ofImpl { sock := sock, state := state }

/-- **Send one datagram** to `target`. Datagram delivery is the kernel's: this completes when the native send
reports its status and promises no reliability or ordering. -/
def Client.sendTo (s : Client) (payload : ByteArray) (target : Std.Net.SocketAddress) : Async Unit :=
  let impl := Client.toImpl s
  guardOpen impl "sendTo" fun _ => Runtime.Io.UdpSocket.sendTo impl.sock payload target

/-- **Receive one datagram**, bounded by `maxSize`. `none` is reserved for the open socket's terminal state:
an in-flight receive settled by `close`, or the owning loop gone. A second concurrent receive is refused with a
busy error; a closed handle is refused loudly. -/
def Client.recvFrom (s : Client) (maxSize : Nat) : Async (Option RecvFrom) :=
  let impl := Client.toImpl s
  ⟨fun k ctx => do
    let admission : Except IO.Error Unit ← impl.state.atomically do
      let st ← get
      if st.closed then return (Except.error (closedError "recvFrom"))
      if st.recvBusy then return (Except.error busyError)
      set { st with recvBusy := true }
      return (Except.ok ())
    match admission with
    | .error e => k (.error e) ctx
    | .ok () =>
        (Runtime.Io.UdpSocket.recvFrom impl.sock maxSize).step
          (fun r ctx' => do
            impl.state.atomically do
              let st ← get
              set { st with recvBusy := false }
            let out ← match r with
              | .ok none => pure (.ok (none : Option RecvFrom))
              | .ok (some d) =>
                  pure (.ok (some { payload := d.payload, source := d.source,
                                    datagramSize := d.datagramSize, truncated := d.truncated }))
              | .error e =>
                  if udpTerminal e then pure (.ok (none : Option RecvFrom))
                  else pure (.error e)
            k out ctx') ctx⟩

/-- **Close the client**, awaiting the native close acknowledgement. An outstanding receive is settled as
`none`; a client that is already closed returns without a second close. -/
def Client.close (s : Client) : Async Unit :=
  let impl := Client.toImpl s
  ⟨fun k ctx => do
    let wasClosed ← impl.state.atomically do
      let st ← get
      if st.closed then return true
      set { st with closed := true }
      return false
    if wasClosed then k (.ok ()) ctx
    else
      (Runtime.Io.UdpSocket.close impl.sock).step
        (fun r ctx' => k (match r with
          | .ok () => .ok ()
          | .error e => if udpTerminal e then .ok () else .error e) ctx') ctx⟩

/-- Read the endpoint this client is bound to. A closed handle fails loudly with the operation's closed voice;
the observation changes no socket state. -/
def Client.localAddr (s : Client) : IO Std.Net.SocketAddress := do
  let impl := Client.toImpl s
  let closed ← impl.state.atomically do pure (← get).closed
  if closed then throw (closedError "localAddr")
  else pure (Runtime.Io.UdpSocket.localAddr impl.sock)

end LeanIn.Net.Udp

end

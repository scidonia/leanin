module

public import LeanIn.Net.Transport
public import LeanIn.Task.Error

public section
/-!
# Listener and connector capabilities

A connected stream, a listener and a connector are separate capabilities. `ConnectedStream` in
`LeanIn.Net.Transport` is the stream itself; this file adds the two roles that produce one or serve one.

`Listener ε L C` is the serving side: bind and name the endpoint, accept a connection through it, and close the
listener. `Connector ε C` is the reaching side: one connect against an address. They are independent records
rather than one bundle, so a transport may implement both, one, or neither: a stream-only fake implements
`ConnectedStream` alone, a server contributes a `Listener`, and a client contributes a `Connector`. `ε` is the
carrier's own error channel and `L` is the listener handle type, which need not equal the connection handle type
`C`.

Every operation is a `Task.EAsync ε` computation, so a failure is a value on the carrier's error channel rather
than a panic.
-/

namespace LeanIn.Net

/-- **A listener capability**: bind an endpoint, report the address actually bound, accept one connection, and
close the listener. `L` is the listener's own handle type and `C` is the connected handle it accepts; the two are
independent so a transport's listener and connection representations may differ. -/
structure Listener (ε : Type) (L : Type) (C : Type) where
  /-- Bind and listen at `addr`. An accepted connection is reported as `C`; the bind's own failure keeps the
  carrier's error channel. -/
  bind : Std.Net.SocketAddress → Task.EAsync ε L
  /-- The address actually bound, which is what a peer needs when the bind asked for an ephemeral port. -/
  sockName : L → Task.EAsync ε Std.Net.SocketAddress
  /-- Wait for and return one accepted connection. -/
  accept : L → Task.EAsync ε C
  /-- Release the listener. A refusal is a failure, not hidden success. -/
  close : L → Task.EAsync ε Unit

/-- **A connector capability**: reach an address and obtain the connected handle `C`. A connector carries no
listener operations, so a transport that only reaches never declares one it does not implement. -/
structure Connector (ε : Type) (C : Type) where
  /-- Connect to `addr` and return the connected handle. -/
  connect : Std.Net.SocketAddress → Task.EAsync ε C

end LeanIn.Net

end

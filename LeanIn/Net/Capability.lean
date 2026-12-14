module

public import LeanIn.Net.Transport
public import LeanIn.Task.Error

public section
/-!
# Listener and connector capabilities

A connected stream, a listener and a connector are separate capabilities. `ConnectedStream` in
`LeanIn.Net.Transport` is the stream itself; this file adds the two roles that produce one or serve one.

`Listener ε L C E` is the serving side: bind and name the endpoint, accept a connection through it, and close the
listener. `Connector ε C E` is the reaching side: one connect against an endpoint. They are independent records
rather than one bundle, so a transport may implement both, one, or neither: a stream-only fake implements
`ConnectedStream` alone, a server contributes a `Listener`, and a client contributes a `Connector`. `ε` is the
carrier's own error channel and `L` is the listener handle type, which need not equal the connection handle type
`C`. `E` is the endpoint type: the address or name a listener binds and reports and a connector reaches. It
defaults to `Std.Net.SocketAddress`, so an IP transport keeps the three-argument `Listener ε L C` and the
two-argument `Connector ε C`, while a transport with another endpoint representation, a filesystem pathname for
instance, applies the same records at its own `E`.

Every operation is a `Task.EAsync ε` computation, so a failure is a value on the carrier's error channel rather
than a panic.
-/

namespace LeanIn.Net

/-- **A listener capability**: bind an endpoint, report the endpoint actually bound, accept one connection, and
close the listener. `L` is the listener's own handle type and `C` is the connected handle it accepts; the two are
independent so a transport's listener and connection representations may differ. `E` is the endpoint type, the
address or name this listener binds and reports; it defaults to `Std.Net.SocketAddress`. -/
structure Listener (ε : Type) (L : Type) (C : Type) (E : Type := Std.Net.SocketAddress) where
  /-- Bind and listen at an endpoint of type `E`. An accepted connection is reported as `C`; the bind's own
  failure keeps the carrier's error channel. -/
  bind : E → Task.EAsync ε L
  /-- The endpoint actually bound. A transport that chooses the endpoint itself, an ephemeral port for instance,
  reports the chosen one here, and it is the endpoint a peer needs to reach the listener. -/
  sockName : L → Task.EAsync ε E
  /-- Wait for and return one accepted connection. -/
  accept : L → Task.EAsync ε C
  /-- Release the listener. A refusal is a failure, not hidden success. -/
  close : L → Task.EAsync ε Unit

/-- **A connector capability**: reach an endpoint of type `E` and obtain the connected handle `C`. A connector
carries no listener operations, so a transport that only reaches never declares one it does not implement. `E`
defaults to `Std.Net.SocketAddress`. -/
structure Connector (ε : Type) (C : Type) (E : Type := Std.Net.SocketAddress) where
  /-- Connect to an endpoint of type `E` and return the connected handle. -/
  connect : E → Task.EAsync ε C

end LeanIn.Net

end

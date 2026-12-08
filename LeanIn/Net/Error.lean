module

public import Std

public section
/-!
# Transport errors

The failure channel the network transports report on, and the TLS configuration and error shapes a consumer
classifies on. This module declares types only: it connects nothing, resolves nothing, and holds no TLS state
machine. The carriers and the TLS bridge are later work; the shapes are fixed here because every later transport
compiles against them.

The general channel keeps the consumer's three-way TLS taxonomy beside it rather than folding the two together:
a transport operation fails with `Error`, and the TLS layer's own failures are `Tls.Error`, which a caller maps
to the channel it reports on.
-/

namespace LeanIn.Net

/-- **What a transport operation can fail with.** `connect` and `dns` name their stage so a caller can report the
failure without parsing a message; `deadline`, `cancelled`, `busy` and `closed` are the state failures a caller
branches on rather than prints; `io` carries the carrier's own description verbatim.

`cancelled` is the caller's explicit cancellation of the operation, delivered as the cancellation value. It is
deliberately distinct from `deadline`: a budget that expires is `.deadline`, while an operation the caller
withdrew is `.cancelled`, and a consumer that treats the two the same loses that distinction. The library never
turns one into the other. -/
inductive Error where
  /-- A connection could not be established; the message is the carrier's description. -/
  | connect (message : String)
  /-- A name could not be resolved; the message is the resolver's description. -/
  | dns (message : String)
  /-- A read or write deadline expired. -/
  | deadline
  /-- The caller explicitly cancelled the operation; this is not a deadline. -/
  | cancelled
  /-- A second reader or writer was refused, or the connection was already claimed. -/
  | busy
  /-- The connection, the read slot behind `recv?`, or the carrier loop that owns the connection is closed. A
  connection whose loop has been released reports here: every operation on that handle is refused, which is what
  a closed handle means, and the existing constructor keeps consumers' exhaustive matches unchanged. -/
  | closed
  /-- The carrier's I/O layer failed; the message is that layer's description. -/
  | io (message : String)

/-- **A carrier's `IO.Error` on the transport channel.** The message is preserved verbatim; the constructor is
`io`, because a carrier reports that it could not perform the operation rather than re-classifying the failure.
Shared so every carrier maps the same way instead of writing its own fold. -/
def Error.ofIO (e : IO.Error) : Error := .io (toString e)

namespace Tls

/-- **What a TLS connection needs from the caller.** `caFile` is the CA bundle the peer is verified against, or
`none` for the platform default. Trust and chain decisions stay in the bridge; this records only the input the
caller chooses. -/
structure Config where
  /-- The CA bundle to verify the peer against, or `none` for the platform default. -/
  caFile : Option System.FilePath := none
  deriving Inhabited

/-- **What a TLS connection fails with**, copied in shape from the consumer's `Nats.Transport.TLS.Error`:
`connect` names an establishment failure, `timeout` a deadline, and `io` the layer below. The finer classes a
requirements list might name are folded into these three because the consumer classifies on three
(`docs/nats-transport-plan.md` §6.3). -/
inductive Error where
  /-- Establishment failed; the message is the bridge's description. -/
  | connect (message : String)
  /-- The handshake or a deadline expired. -/
  | timeout
  /-- The stream below failed; the message is that stream's description. -/
  | io (message : String)
  deriving Repr, BEq, DecidableEq

end Tls

end LeanIn.Net

end

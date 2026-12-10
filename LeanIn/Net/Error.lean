module

public import Std

public section
/-!
# Transport errors

The failure channel the network transports report on. This module declares the type only: it connects nothing, it
resolves nothing, and it holds no protocol state. The shape is fixed here because every transport compiles
against it.

A transport operation fails with `Error`; a layer built on a transport maps its own failures to this channel
where it reports them.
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

end LeanIn.Net

end

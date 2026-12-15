module

public import LeanIn.Net.Transport
public import LeanIn.Runtime.Io
import LeanIn.Runtime.Net

public section
/-!
# A local pipe pair and its two ends

`LeanIn.Net.Pipe` creates one connected byte stream with two ends using `socketpair(AF_UNIX, SOCK_STREAM)`, and
adopts each end separately on the carrier loop selected for that end. `pair` returns both ends unadopted, so a
caller chooses a loop per end and the two adoptions are independent of one another.

Adoption opens the end's descriptor as a `uv_pipe_t` on the selected loop's own shim context. The end therefore
lives in that loop's native context, and every operation it takes through `Io.Conn` is submitted there; a loop's
own thread is the one that allocates and opens the handle, whatever thread asked for the adoption.

An `End` is a one-shot token: `End.adopt` consumes it, and a second adoption is refused rather than resubmitting
a descriptor the first call already gave away; disposing an already spent end is a no-op. `End.dispose` closes an
end that will not be adopted, so a pair whose ends are not both used does not leak a descriptor; a close that
fails is raised rather than reported as a successful disposal.

The types and operations behind this facade are declared in `LeanIn.Runtime.Io` beside the private native
bindings they need: `pair`, `End`, `End.adopt`, and `End.dispose` are exposed under this namespace by that
module, and the raw pair/open/close bindings stay private to it. This module adds the `ConnectedStream`
dictionary an adopted end is driven through.
-/

namespace LeanIn.Net.Pipe

/-- **The `ConnectedStream` dictionary for an adopted pipe end.** The connection `End.adopt` returns keeps the
carrier's own `IO.Error` channel: `read` is one bounded receive, so a call returns at most the requested bytes
and `none` at end of stream; `write` submits the whole buffer as one write and reports its length, because the
carrier holds no user-space output buffer to advance through; `flush` succeeds without native work; and `close`
awaits the native close acknowledgement, reporting a refusal rather than success for an end that is still open.

The dictionary is over the adopted connection alone, so the caller pairs it with whichever `Runtime.Conn` its
`End.adopt` returned and needs no loop argument of its own. -/
def connectedStream : ConnectedStream IO.Error Runtime.Conn where
  read := fun c size => Runtime.Io.recv c size
  write := fun c bytes => do
    Runtime.Io.send c bytes
    return bytes.size
  flush := fun _ => pure ()
  close := fun c => Runtime.Io.closeWait c
  recv? := some (fun hooks clock c stop deadline => LeanIn.Runtime.Conn.recv? c hooks clock stop deadline)

end LeanIn.Net.Pipe

end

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

The types and operations behind this facade are declared in `LeanIn.Runtime.Io` beside the private native bindings they need: `pair`, `End`, `End.adopt`, and `End.dispose` are exposed under this namespace by that
module, and the raw pair/open/close bindings stay private to it. This module adds the `ConnectedStream` dictionary an adopted end is driven through. Its optional write-side finish field is wired to `Runtime.Io.shutdown`: Pipe socketpair
ends and Unix endpoints are finish-capable, while managed process stdio and adopted self-stdio connections carry a per-connection finish-incapable capability so `Io.shutdown` returns the typed `connFinishUnsupportedError` before any native shutdown, leaving the connection unchanged so ordinary I/O remains subject to that descriptor's direction (Process managed stdio: parent writes on `Process.stdin`, parent reads on `Process.stdout`/`Process.stderr`; self-stdio: per adopted descriptor), and
`close` remains the full release.
-/

namespace LeanIn.Net.Pipe

/-- **The `ConnectedStream` dictionary for an adopted pipe end.** The connection `End.adopt` returns keeps the
carrier's own `IO.Error` channel: `read` is one bounded receive, so a call returns at most the requested bytes
and `none` at end of stream; `write` submits the whole buffer as one write and reports its length, because the
carrier holds no user-space output buffer to advance through; `flush` succeeds without native work; `close`
awaits the native close acknowledgement, reporting a refusal rather than success for an end that is still open;
and `finish?` submits the shim's native write-side shutdown through `Runtime.Io.shutdown`.

When a finish is admitted it is idempotent after success and completes when the loop accepts the native shutdown, not when the peer acknowledges it; it leaves the read side and the handle open, so reads keep working until `close`.
On a socketpair or socket whose native shutdown succeeds the peer observes end of stream while this end still reads; a non-socket finish-capable descriptor whose native shutdown is refused surfaces the typed `IO.Error` rather than reporting success.
Pipe socketpair ends and Unix endpoints are finish-capable and inherit these semantics; managed process stdio ends (unpinned `Process.spawn` and pinned `Process.spawnPinned`, stdin/stdout/stderr) and
all adopted self-stdio ends are finish-incapable by construction, so the shared dictionary's `Io.shutdown` call returns `connFinishUnsupportedError` (`Io: the connection does not support a write-side finish`, matched by `isConnFinishUnsupported`)
before any lifecycle-state change or native shutdown: through `ConnectedStream.finish` they report `FinishError.stream` carrying that typed `IO.Error`, the refusal leaves the connection unchanged so ordinary I/O remains subject to that descriptor's direction (Process managed stdio: parent writes on `Process.stdin`, parent reads on `Process.stdout`/`Process.stderr`; self-stdio: per adopted descriptor), and `close` remains the full release.
No finish path reaches the shim's `SUB_CLOSE` drain hang.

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
  finish? := some (fun c => Runtime.Io.shutdown c)

end LeanIn.Net.Pipe

end

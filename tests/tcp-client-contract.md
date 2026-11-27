# TCP client contract

The public executable is `tcpClient`. These checks use a local Python TCP fixture; no external network is
involved. The executable is built separately with `nix develop -c lake build tcpClient`.

## TC1 — a client exchange crosses the native connect path

**Actor:** the `tcpClient` executable, from LeanIn's own event loop.

**When:** it connects to a local TCP echo fixture, sends `hello`, and reads the reply.

**Then:** it prints exactly

```
tcpClient|sent=5|received=hello
```

and exits 0. The fixture reads the bytes from the accepted connection and returns those same bytes, so the
assertion binds the sent and received values rather than only the presence of a token.

## TC2 — a refused connect is an error, not a client

**Actor:** the `tcpClient` executable.

**When:** it connects to an IPv4 loopback port with no listener.

**Then:** it exits nonzero and prints a line beginning `tcpClient|error=`. It does not print a successful
exchange line. The fixture obtains an unused port by binding and closing a socket immediately before the run;
the race is bounded to the local machine and the assertion is the failure mode, not a timing value.

## Limits

The checks run on Linux loopback. They observe the public executable's stdout and exit status; they do not
observe libuv internals, and they do not establish behavior under a real network partition or an OS-level
connect timeout.

## TC3 — an idle receive deadline expires

**Actor:** the `tcpClient` executable.

**When:** the fixture accepts the connection but sends nothing, and the client asks for a 100 ms receive
deadline.

**Then:** the client exits nonzero and prints `tcpClient|error=Tcp.Client: the receive deadline expired`. The
fixture's silence is the condition under test, and the assertion names the deadline path rather than any
socket failure.

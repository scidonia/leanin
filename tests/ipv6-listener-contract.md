# IPv6 listener contract

The public listener surface binds loopback sockets by address family: the IPv6 loopback `::1` with
IPv6-only set, the v4-mapped loopback `::ffff:127.0.0.1` with its IPv4 mapping preserved, and the IPv6
wildcard `::` only when the caller passes the named `dualStack := true` option. Each scenario drives a
temporary consumer executable through `Runtime.Listener.bind`, `Runtime.Listener.sockName`,
`Runtime.Listener.accept`, `Runtime.Conn.recv`/`Runtime.Conn.send`, and the peer address observable
`Runtime.peerAddr`, with local Python loopback clients acting as the peers. Nothing reaches a network
beyond loopback, and no assertion consumes elapsed time.

The fixture builds one Lean executable in a temporary Lake project that requires the repository it is
run in and links the repository's own shim. Its output is a sequence of records:

```
il1|bind|outcome=refused|error=<text>
il1|sockName|outcome=ok|family=<v4|v6>|segments=<eight comma-separated UInt16>|port=<n>
il1|echo|outcome=ok|accepted=1|bytes=<n>
il1|peer|outcome=ok|family=<v4|v6>|segments=<eight>|port=<n>
il1|peer|outcome=none
il2|default|outcome=refused|error=<text>
il2|default|outcome=bound|family=<v4|v6>|segments=<eight>|port=<n>
il2|explicit|outcome=refused|error=<text>
il2|explicit|outcome=bound|family=<v4|v6>|segments=<eight>|port=<n>
il2|explicitEcho|outcome=ok|accepted=2|sizes=<n>,<m>
il3|bind|outcome=refused|error=<text>
il3|sockName|outcome=ok|family=<v4|v6>|segments=<eight>|port=<n>
il3|peer|outcome=ok|family=<v4|v6>|segments=<eight>|port=<n>
il3|peer|outcome=none
```

A Python client writes its own observations, binding each connection's destination and source to the
locally recorded fields:

```
client|il1|outcome=ok|src_port=<n>|dst_family=AF_INET6|dst_addr=::1|dst_port=<n>|sent_hex=<hex>|recv_hex=<hex>
client|il1|outcome=error|error=<text>
client|il1|outcome=skipped|reason=<text>
client|il2|outcome=ok|id=<A|B>|dst_family=<AF_INET6|AF_INET>|dst_addr=<address>|dst_port=<n>|sent_hex=<hex>|recv_hex=<hex>
client|il2|outcome=error|id=<A|B>|error=<text>
client|il2|outcome=skipped|reason=<text>
client|il3|outcome=ok|src_port=<n>|dst_family=AF_INET|dst_addr=127.0.0.1|dst_port=<n>|sent_hex=<hex>|recv_hex=<hex>
client|il3|outcome=error|error=<text>
client|il3|outcome=skipped|reason=<text>
```

Ports and addresses are compared as parsed fields: a port as an integer, an IPv6 address as its exact
eight-segment tuple, and an echo as the exact byte string. A bind refusal is a normal record and the
scenario's own `Then` rejects it; it is not a setup failure. Each driver also emits
`<scenario>|ready|outcome=ok` after it has recorded its bind attempts: that marker is the fixture's
readiness signal, not a scenario outcome, and the `Then` ignores it. A failed build, a temporary project
or executable that cannot be created, an absent `python3`, a driver that never signals readiness, or a
fixture watchdog expiry is a setup error.

## Command

```bash
nix develop -c bash tests/ipv6-listener-contract.sh IL1
```

The same command with `IL2` or `IL3` runs the other scenarios. Each invocation builds the temporary
driver against the tree the fixture sits in, starts it, polls its own output for the driver's readiness
marker, runs the loopback peers, requires the driver to exit normally, and then evaluates the parsed
records. Exit status 0 means the scenario and its controls hold; 1 means the scenario's own `Then` does
not hold; 2 is a setup error.

## IL1 — the IPv6 loopback listener reports `::1` and echoes one connection

**Actor.** A temporary consumer executable built and linked by the fixture, driving the public listener
and connection operations, together with one Python IPv6 loopback client.

**Boundary.** `nix develop -c bash tests/ipv6-listener-contract.sh IL1`. The executable calls
`Runtime.Listener.bind (.v6 ::1, port 0)` with the default options, reads `Runtime.Listener.sockName`,
and accepts one connection; the Python peer connects to the returned address and port.

**Given.** The executable has bound its listener on the IPv6 loopback at an ephemeral port and holds the
fixed payload `ipv6-listener-il1-echo`.

**When.** The Python client binds its own socket to `::1` on an ephemeral source port, opens an
`AF_INET6` connection to the address the executable reported, sends the fixed payload, shuts down its
write side, and reads until end of stream. The executable accepts the connection, reads the accepted
connection's peer address with `Runtime.peerAddr`, reads the payload to end of stream, sends the
accumulated bytes back, and shuts its write side down.

**Then.** The fixture asserts, from parsed fields:

- **IL1-O1 — the bound address is the IPv6 loopback.** Exactly one successful `sockName` record is
  present, its `family` is `v6`, its `segments` are exactly `0,0,0,0,0,0,0,1`, and its `port` is a
  positive integer. A refused bind, a `v4` family, or any other address does not satisfy the clause.
- **IL1-O2 — the peer connects to that same returned port over IPv6.** The client reaches an `AF_INET6`
  connection to destination `::1` at exactly the record's port and completes the exchange.
- **IL1-O3 — the exact payload is echoed.** The client's recorded `sent_hex` is the fixed payload's
  bytes and its `recv_hex` equals that `sent_hex` exactly; an empty, partial, or different response does
  not satisfy the clause.
- **IL1-O4 — the accepted peer is the native IPv6 client at its recorded source port.** Exactly one
  `peer` record is present for that connection, its `outcome` is `ok`, its `family` is `v6`, its
  `segments` are exactly `0,0,0,0,0,0,0,1`, and its `port` equals the client's recorded `src_port`.
  The peer port is compared with the source port of the same exchange, so a listener's own port, a `v4`
  peer, or a missing peer record does not satisfy the clause.

**Mechanism.** `Listener.bind` converts the address to its family and wire bytes, asks the shim to bind
and listen, and decodes the shim's packed bound address into the `sockName` the caller reads. The default
route for `::1` sets `UV_TCP_IPV6ONLY`, so the socket carries IPv6 traffic only. The pump or the
default-context loop delivers the accept, and the connection's reads and writes complete in order; the
echo is the bytes the server accumulated from that one connection. `Runtime.peerAddr` reads the accepted
socket's peer family, sixteen address bytes, and port from the shim, so the native client's own `::1`
and source port are observable as the peer of that connection.

**Limits, stated.** The scenario binds the loopback address only and asserts one connection. It does not
claim a wildcard bind or a dual-stack socket; IL2 covers those, and the mapped IPv6 peer is IL3's claim.

## IL2 — the wildcard bind is refused by default and explicit dual-stack serves both families

**Actor.** A temporary consumer executable built and linked by the fixture, performing both bind
attempts on the wildcard address, together with two separately created Python loopback clients, one
`AF_INET6` and one `AF_INET`.

**Boundary.** `nix develop -c bash tests/ipv6-listener-contract.sh IL2`. The executable first calls
`Runtime.Listener.bind (.v6 ::, port 0)` with the default options and records the outcome, then calls
`Runtime.Listener.bind (.v6 ::, port 0) (dualStack := true)`, reads its `sockName`, and accepts two
connections from that one listener.

**Given.** The executable has attempted the default wildcard bind and then the explicit dual-stack
wildcard bind, and it holds the two distinct fixed payloads `il2-alpha-dual-stack` and
`il2-beta-mapped`.

**When.** Each client opens its own connection to the port the explicit bind reported: the first over
`AF_INET6` to `::1`, the second over `AF_INET` to `127.0.0.1`. Each sends its own payload, shuts down its
write side, and reads until end of stream. The executable accepts both connections on the one explicit
listener and echoes each connection's accumulated bytes back.

**Then.** The fixture asserts, in this order:

- **IL2-O1 — the default wildcard bind is refused.** The run records exactly one `default` attempt and
  its `outcome` is `refused`. A successful default bind, whatever address it returned, does not satisfy
  the clause, and neither does a run that skips the default attempt.
- **IL2-O2 — the explicit option returns the wildcard.** The run records an `explicit` bind with
  `outcome=bound`, `family=v6`, and a port. The exact wildcard detector — `family` is `v6` and all eight
  segments are zero — is applied to that record and must report wildcard-present. This is the same-run
  affirmative control: the detector that rejects the default attempt is shown able to observe a wildcard
  address on the explicit result. A record that is not exactly `::` does not satisfy the clause.
- **IL2-O3 — both families reach the same port.** The `AF_INET6` client's destination is `::1` at the
  explicit bind's port, and the `AF_INET` client's destination is `127.0.0.1` at that same port. Each
  client is a separately created socket.
- **IL2-O4 — one listener accepts both connections.** The run records exactly two accepts on the
  explicit listener, and the recorded received sizes are the two payload lengths. A run that accepted a
  different number of connections does not satisfy the clause.
- **IL2-O5 — each client receives its own exact payload.** For each client, its `sent_hex` is its own
  fixed payload and its `recv_hex` equals that `sent_hex`. A crossed payload, an empty response, or a
  truncated response does not satisfy the clause.

**Mechanism.** A wildcard IPv6 bind without the option is refused at the Lean boundary, so the default
call raises instead of binding. With `dualStack := true`, the address validator admits `::`, and the
shim binds the wildcard with no `UV_TCP_IPV6ONLY`, leaving the kernel's IPv4 mapping in place. The one
listening socket therefore accepts a native IPv6 peer and an IPv4 peer on the same port; the IPv4 peer
arrives as an IPv4-mapped IPv6 peer internally, which is why the same handle can serve it. The listener
accepts twice in order and echoes each connection's own accumulated bytes on that connection, so the two
payloads cannot cross.

**Limits, stated.** The scenario asserts that both families are served on one explicit wildcard bind. It
does not assert the peer address a wildcard listener reports; the mapped-loopback peer result is IL3's
claim. It also does not claim anything about the default attempt's TCP state, only that the call is
refused.

## IL3 — an IPv4 peer on the mapped-loopback listener is reported as a mapped IPv6 peer

**Actor.** A temporary consumer executable built and linked by the fixture, together with one Python
`AF_INET` loopback client bound to a recorded ephemeral source port.

**Boundary.** `nix develop -c bash tests/ipv6-listener-contract.sh IL3`. The executable calls
`Runtime.Listener.bind (.v6 ::ffff:127.0.0.1, port 0)` with the default options, reads `sockName`,
accepts one connection, and reads the accepted connection's peer address with `Runtime.peerAddr`.

**Given.** The executable has bound the v4-mapped loopback listener at an ephemeral port. The Python
client binds its own socket to `127.0.0.1` on an ephemeral source port before connecting, so the source
port is a recorded field rather than an inference.

**When.** The client connects to `127.0.0.1` at the listener's reported port, sends the fixed payload
`il3-mapped-peer-echo`, shuts down its write side, and reads until end of stream. The executable accepts
the connection, reads the peer address, reads the payload to end of stream, and echoes the accumulated
bytes back.

**Then.** The fixture asserts, from parsed fields:

- **IL3-O1 — the bound address is the mapped loopback.** The `sockName` record has `family=v6`, segments
  exactly `0,0,0,0,0,65535,32512,1` (`::ffff:127.0.0.1`), and a positive port.
- **IL3-O2 — the client's destination is the reported listener.** The client's `dst_family` is
  `AF_INET`, its `dst_addr` is `127.0.0.1`, and its `dst_port` equals the `sockName` port.
- **IL3-O3 — the accepted peer is a mapped IPv6 address at the client's source port.** The peer record's
  `family` is `v6`, its segments are exactly `0,0,0,0,0,65535,32512,1`, and its port equals the client's
  recorded `src_port`. A `v4` peer record, the listener's own port, or any other address does not satisfy
  the clause.
- **IL3-O4 — the exact payload is echoed.** The client's `sent_hex` is the fixed payload's bytes and its
  `recv_hex` equals that `sent_hex` exactly.

**Mechanism.** The mapped-loopback bind leaves `UV_TCP_IPV6ONLY` unset, so the kernel accepts the IPv4
SYN through the address's mapping. The kernel's accepted peer address is `AF_INET6` with the mapped form
of `127.0.0.1`, and the shim reports the peer family and sixteen address bytes; the Lean peer decoder
returns that `AF_INET6` address and the peer port. The listener does not normalize the peer back to
IPv4, which is what makes the accepted-peer relation observable as a mapped IPv6 address.

**Limits, stated.** The scenario asserts one mapped-loopback listener and one IPv4 peer. It does not
claim a dual-stack wildcard bind, which IL2 covers, and it does not claim that the peer address is
rewritten to IPv4; the mapped IPv6 result is the claim.

## Setup failures and the scenario's own failures

A missing or failing temporary build, a temporary project or executable that cannot be created, an
absent `python3`, a fixture invocation error, a driver that never signals readiness, a driver that does
not exit normally after the exchange, or a watchdog expiry exits 2. A refused bind, a client connection
or echo failure, a missing or malformed record, and every assertion above that does not hold are the
scenario's own `Then`, reported against the parsed fields and exiting 1. A bind refusal and a
non-timeout connection or echo failure remain scenario outcomes; a socket timeout or fixture watchdog
expiry is a setup error.

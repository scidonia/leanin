# TCP claim contract

`Tcp.Client.claim` is the exclusive read-and-write handoff a layer takes before it owns a connected socket itself — the TLS stream is the first caller. The public executable is `tcpClaim`; each scenario is one invocation against a local Python peer. No external network is involved.

The handoff's promise has two halves. An admissible client hands the underlying `Runtime.Conn` over exactly once, and every later socket operation on the `Tcp.Client` either refuses or stays available as the documented teardown path. A claim must not be taken while another owner is using the socket: an admitted receive, an admitted write, or an earlier claim is a typed `.busy`, and a closed or shut-down client is a typed `.closed`.

Every refusal below runs beside an affirmative control on a second connection of the same process, driven by the same executable with the same detector: the control's claim or operation reports `ok` where the target reports the refusal. Without that control a refusal line could be the executable never claiming anything at all.

## C1a — a claim is refused while a receive is admitted

**Actor:** the `tcpClaim` executable, from LeanIn's own event loop.

**Given:** a local peer that accepts two connections and holds both open and silent, and a control connection on which the executable claims and reports `ok`.

**When:** on the target connection the executable starts one receive — admitted, then parked on the silent peer — waits until that receive has been admitted, and calls `claim`.

**Then:** the claim reports the typed `busy` constructor, and the control's claim reported `ok` in the same run. The line is exactly

```
tcpClaim|case=read-busy|control=ok|claim=busy
```

## C1b — a claim is refused while a write is admitted

**Actor:** the `tcpClaim` executable.

**Given:** the same silent peer, which never reads, and the same successful control claim.

**When:** on the target the executable starts one `sendAll` of 16 MiB — larger than any kernel socket buffer, so the admitted write cannot complete — waits until it has been admitted, and calls `claim`.

**Then:** the claim reports `busy`, and the control's claim reported `ok`.

```
tcpClaim|case=write-busy|control=ok|claim=busy
```

## C1c — a second claim is refused

**Actor:** the `tcpClaim` executable.

**Given:** the silent peer and the successful control claim.

**When:** on the target the executable claims once and then claims again on the same client.

**Then:** the first claim reports `ok`, the second reports `busy`, and the control's reported `ok`.

```
tcpClaim|case=second-claim|control=ok|first=ok|second=busy
```

## C1d — a claim after close or shutdown is refused as closed

**Actor:** the `tcpClaim` executable.

**Given:** the silent peer and the successful control claim.

**When:** on one target the executable closes the client twice and then claims; on a second target it shuts the write side down and then claims.

**Then:** close is idempotent (`ok` twice), and each claim reports the typed `closed` constructor rather than `busy` — the client is terminal, not merely occupied.

```
tcpClaim|case=closed-after-close|control=ok|close1=ok|close2=ok|claim=closed
tcpClaim|case=closed-after-shutdown|control=ok|shutdown=ok|claim=closed
```

## C1e — a claimed client refuses socket work and stays closeable

**Actor:** the `tcpClaim` executable.

**Given:** a local peer that sends `hi` on each accepted connection and echoes what it receives.

**When:** on the control connection the executable performs a receive, a send, a `sendAll` and a shutdown; on the target connection it claims, then performs the same four operations and closes twice.

**Then:** every control operation is admitted, every target operation is refused, and both closes return `ok` — the claim ends read and write admission while leaving teardown available and idempotent.

```
tcpClaim|case=refused-after-claim|claim=ok|control=ok,ok,ok,ok|target=refused,refused,refused,refused|close=ok,ok
```

## Limits

The checks observe the public executable's stdout and exit status on Linux loopback. They do not observe the private admission bits, and they do not establish behavior under a second carrier or under a host-level network failure. A refused operation is observed as the executable's own `refused` word, not as a native error code. The write-busy fixture depends on a socket buffer smaller than 16 MiB, which holds on Linux loopback with default settings; the peer never reads, which is what keeps the write admitted at the moment of the claim.

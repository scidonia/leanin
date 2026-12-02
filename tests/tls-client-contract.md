# Verified TLS client contract

The public executable is `tlsClient`; the fixture is `tests/tls-fixture.sh` plus `tests/tls-fixture.py`. Every
run generates a temporary certificate authority and one server certificate whose subject alternative names are
`IP:127.0.0.1` and `DNS:localhost`; a second, unrelated authority is generated as the wrong-CA anchor. All
listeners bind loopback and exist only for the run.

The checks are **manual**: they are socket fixtures against local loopback peers, under the policy comment in
`.github/workflows/ci.yml`, which keeps the TCP and WebSocket client fixtures out of CI for the same reason. CI's
gate job builds the library only, and the library's default build links neither `libuv` nor OpenSSL; the
executables are built on demand.

## The trusted base

The sc-tls-lean `Tls.Session` is backed by a trusted native OpenSSL bridge. These scenarios observe what the stream reports — a chain refusal, a name
refusal, a typed deadline, a clean end, a truncation — and they do not prove that OpenSSL verified a chain,
matched a name, or detected a truncation. That distinction is part of the contract: a green run is evidence about
this client's routing of the peer's identity, deadline, and end-of-stream, not a proof of the library below it.

## S1 — a verified connection exchanges bytes, with the identity the caller configured

**Actor:** the `tlsClient` executable.

**When:** it connects to the TLS fixture with the generated authority as `caFile` and exchanges `hello` twice: once
naming `127.0.0.1` (an IP literal) and once naming `localhost` (a host name).

**Then:** both exchanges return exactly `hello`, and on the fixture's two connections the recorded SNI is empty
for the literal and `localhost` for the name — the configured identity reaches verification and, only for a name,
the handshake. Both server records show the same five application bytes echoed.

```
tlsClient|exchange|received=hello|close2=ok
tlsClient|hostname|received=hello|close2=ok
conn0|sni=|handshake=ok|echoed=5
conn1|sni=localhost|handshake=ok|echoed=5
```

## S2 — an untrusted chain is a typed refusal with no application byte

**Actor:** the `tlsClient` executable.

**Given:** the same fixture behind a byte relay that records every client byte and parses nothing, and a second
authority that signed nothing the listener presents.

**When:** a control client with the signing authority exchanges `ctl`, then the target calls with the unrelated
authority, then a plain control sends a literal `CONNECT` line through the relay.

**Then:** the control's three application bytes cross and are echoed; the target fails with `Tls.Error.connect`
whose message names the chain check; the relay's record of the **target's own wire** is a TLS handshake with no
`application_data` record (`app=no`, records `22` and at most an alert) and no plaintext `CONNECT` anywhere in
the stream; and the plain control's 27-byte `CONNECT` is recognized by the same detector — the affirmative
control for the target's absence.

```
tlsClient|exchange|received=ctl|close2=ok
tlsClient|error=connect|the server's certificate chain did not verify: …
conn0|sni=|handshake=ok|echoed=3
conn1|sni=|handshake=fail
relay0|tls=yes|connect=no|app=yes|records=22,23|parsed=…|bytes=…
relay1|tls=yes|connect=no|app=no|records=22|parsed=1522|bytes=1522
relay2|tls=no|connect=yes|app=no|records=|parsed=0|bytes=27
```

## S3 — a trusted chain naming another address is a typed name refusal

**Actor:** the `tlsClient` executable.

**Given:** the same trusted fixture behind the recording relay, whose certificate names `IP:127.0.0.1` only in
the address form.

**When:** a control connects naming `127.0.0.1`, then the target connects to the same listener naming
`127.0.0.2`, then a plain control sends a literal `CONNECT` line.

**Then:** the control's bytes cross and are echoed; the target fails with a `Tls.Error.connect` whose message
names the identity mismatch against `127.0.0.2`; the relay's record of the target's wire is a TLS handshake with
no `application_data` record and no plaintext `CONNECT`; the plain control's `CONNECT` is recognized by the same
detector, and the successful control connection reports `app=yes` with the same parser.

```
tlsClient|hostname|received=ctl|close2=ok
tlsClient|error=connect|the server's certificate does not match 127.0.0.2: IP address mismatch
conn0|sni=|handshake=ok|echoed=3
conn1|sni=|handshake=fail
relay0|tls=yes|connect=no|app=yes|records=22,23|parsed=…|bytes=…
relay1|tls=yes|connect=no|app=no|records=22|parsed=1522|bytes=1522
relay2|tls=no|connect=yes|app=no|records=|parsed=0|bytes=27
```

## S4 — a stalled handshake fails as a typed deadline within its bound

**Actor:** the `tlsClient` executable.

**Given:** a plain loopback listener that accepts one connection, records the client's first bytes, and then
withholds every server byte.

**When:** the executable connects and starts TLS with a 2000 ms handshake bound.

**Then:** the listener's record is a TLS handshake record (`0x16`, version `0x03 0x01..0x04`), so a stalled
handshake rather than a listener that never accepted was exercised; the start reports `Tls.Error.timeout`; and the
measured elapsed time is within 2250 ms — the configured bound plus a 250 ms scheduling margin, not a second
deadline.

```
stall|tls=yes|bytes=1522
tlsClient|error=timeout|elapsedMs=2003
```

## S5 — a cut stream is a typed I/O failure, and a close_notify is not

**Actor:** the `tlsClient` executable.

**Given:** one fixture that completes the handshake, sends `pong`, and then closes the TCP socket **without** a
close_notify; and, in the same run, a control fixture that sends `pong` and then a real close_notify.

**When:** the executable reads from each connection until the stream ends, and then reads once more.

**Then:** the control's read after `pong` is the clean end of stream (`eof`), and a further read is `eof` again;
the target's read after `pong` is `Net.Error.io` whose message names the missing close_notify as a truncated
stream, and a further read repeats that typed error rather than parking. The same detector that calls one an EOF
calls the other an error, in one run.

```
tlsClient|data=pong|eof|second=eof
tlsClient|data=pong|error=io|the TLS stream ended without a close_notify (truncated)|second=io|the TLS stream ended without a close_notify (truncated)
cut|notify=none
```

## S6 — a peer's close_notify is a clean end of stream

**Actor:** the `tlsClient` executable.

**When:** against the clean-close fixture, it reads `pong` and then reads again.

**Then:** the second read is `none`, the stream's orderly end, and the fixture records that it sent the
close_notify.

```
tlsClient|data=pong|eof|second=eof
cleanclose|notify=sent
```

## S7 — a plaintext line can be read before the same socket is upgraded

**Actor:** the `tlsClient` executable.

**Given:** a plain loopback listener that sends the NATS `INFO` line in plaintext and then wraps the **same**
socket server-side in TLS.

**When:** the executable reads the line with `Tls.readPreface`, starts TLS on the same `Tcp.Client`, and sends one
`CONNECT` line over the resulting stream.

**Then:** the preface is exactly the listener's `INFO` line — its bytes are compared through a hex encoding, not
a length — the upgrade succeeded, the listener received exactly `CONNECT {"verbose":false}\r\n` **after** the
handshake and nothing after it (the byte-encoded records bind both), and the executable reads the listener's
`OK`.

```
tlsClient|prefaceBytes=51|prefaceHex=494e464f207b226d61785f7061796c6f6164223a313034383537362c22746c735f7265717569726564223a66616c73657d0d0a|upgraded|received=OK
preface|upgraded|connectHex=434f4e4e454354207b22766572626f73653a66616c73657d0d0a
preface|after=
```

## S8 — one writer is admitted, and buffers reach the peer in order

**Actor:** the `tlsClient` executable.

**Given:** a TLS fixture that drains 16 MiB and then echoes the next three application bytes.

**When:** one task starts a 16 MiB `sendAll` (larger than any kernel socket buffer, so it is admitted and cannot
complete), the executable makes a second `sendAll` while that write is admitted, waits for the first to complete,
and then sends `a`, `b`, `c` in one call.

**Then:** the second attempt is the typed `busy`; and the fixture echoes exactly `abc`, so the three buffers
reached it in the order given.

```
tlsClient|busy=busy|ordered=abc
writes|drained=16777216|echoed=abc
```

## S9 — a plaintext suffix after the greeting is refused before any TLS byte

**Actor:** the `tlsClient` executable.

**Given:** a plain loopback listener whose **target** connection sends the `INFO` line followed by a stale
protocol suffix (`PUB tls.tail 4` and its body) in one write, and whose two control connections carry, in the same
run, a real TLS ClientHello and a literal `CONNECT` line.

**When:** the controls run first, then the target calls `Tls.readPreface`.

**Then:** the same detectors that recognize the controls' TLS record and `CONNECT` line recognize **neither** on
the target; the target bytes total zero, so the suffix was not reinterpreted as ciphertext and no protocol byte
was sent; and the executable reports `Tls.Error.connect` naming the bytes after the plaintext line. This is the
refusal the oracle's `TLS5` models.

```
tail0|tls=yes|connect=no|bytes=1522
tail1|tls=no|connect=yes|bytes=27
tail2|tls=no|connect=no|bytes=0
tlsClient|error=connect|the listener sent bytes after the plaintext line; refused before TLS: 20 byte(s)
```

## S10 — a peer that offers only TLS 1.1 is refused, and 1.2 is not

**Actor:** the `tlsClient` executable.

**Given:** a fixture whose first connection caps the server at TLS 1.1 (with `SECLEVEL=0`) and whose second is a
normal TLS 1.2+ echo.

**When:** the executable connects to each in turn with the same `caFile`.

**Then:** the 1.1 attempt fails with `Tls.Error.connect` naming the protocol-version alert; the 1.2 control
exchanges `hello`; and the fixture records the cap and failure on connection 0 and the echo on connection 1.

```
tlsClient|error=connect|the TLS handshake failed: … tlsv1 alert protocol version
tlsClient|exchange|received=hello|close2=ok
conn0|servermax=1.1|handshake=fail
conn1|sni=|handshake=ok|echoed=5
```

## S11 — `SSL_CERT_FILE` anchors a chain with no `caFile`

**Actor:** the `tlsClient` executable.

**Given:** the TLS echo fixture and a config with no `caFile`; the generated CA is named only through the
environment.

**When:** the executable exchanges `hi` with `SSL_CERT_FILE` pointing at that CA; then the same client runs with
the ambient platform bundle (or with both variables absent) and no additional CA.

**Then:** the first verifies and receives `hi`; the control is a typed chain refusal that never reaches an
exchange; and the fixture records the successful echo and the refused handshake. The two runs differ only in the
environment location.

```
tlsClient|exchange|received=hi|close2=ok
tlsClient|error=connect|the server's certificate chain did not verify: …
conn0|sni=|handshake=ok|echoed=2
conn1|sni=|handshake=fail
```

## S12 — `SSL_CERT_DIR` anchors a chain with no `caFile`

**Actor:** the `tlsClient` executable.

**Given:** the TLS echo fixture, a directory holding the generated CA under its OpenSSL hash name
(`openssl rehash`), an empty directory, and a config with no `caFile`.

**When:** the executable exchanges `hi` with `SSL_CERT_DIR` naming the hashed directory; then the same client runs
with `SSL_CERT_DIR` naming the empty directory.

**Then:** the first verifies and receives `hi`; the control is a typed chain refusal; and the fixture records the
echo and the refused handshake.

```
tlsClient|exchange|received=hi|close2=ok
tlsClient|error=connect|the server's certificate chain did not verify: …
conn0|sni=|handshake=ok|echoed=2
conn1|sni=|handshake=fail
```

## Limits

The checks observe the public executable's stdout and exit status, and the fixture's records of what crossed the
socket. They do not observe OpenSSL internals, the private TLS state, or the kernel's socket buffers; the
write-busy phase relies on 16 MiB exceeding the loopback socket buffer, which holds with default Linux settings,
and on the writer having submitted before the probe runs (both are in one step on one carrier).
The contracted trust sources are deliberately narrowed to the ones a fixture can establish offline: `caFile`
(S1–S3), `SSL_CERT_FILE` (S11), `SSL_CERT_DIR` (S12), and the TLS 1.2 minimum (S10). The one source implemented
but uncontracted is the **compiled default store** the same loader uses when neither variable is set: OpenSSL's
`OPENSSLDIR` file and directory, `$OPENSSLDIR/cert.pem` and `$OPENSSLDIR/certs` — on this dev shell the OpenSSL
build's `/nix/store/cxd8d2vg70c3pa31v2473hphaa1v0j44-openssl-3.5.8/etc/ssl`, as `openssl version -d` reports. A certificate in that store (the host or nix CA bundle) would
exercise it; installing one is a host mutation that would not reproduce on another machine or in CI, so this
contract does not stage it and claims no coverage of it. A host name is verified only when the
caller supplies one to `Tls.start`; `Tls.connect host port` does not exist yet because it depends on the TCP
client's host resolution (N2), so every scenario connects with `Tcp.connect` first. No check reaches a public CA,
another host, or a network outside loopback.

S2/S3's target-wire check is a defense-in-depth cross-check, not an independently cuttable outcome: the plaintext
fallback it rules out is also blocked by the claim contract (C1), and a cut that leaves C1 intact cannot make the
wire check fail. The refusal outcomes themselves carry their reds from the same copy's verification cut. The
close's bounded alert write has no scenario for the same kind of reason: a ~30-byte record parks only when the
send buffer is full to within its size, which a public caller cannot stage deterministically. It is recorded as a
defensive bound; the only test that would exercise it is a controlled write injected at the stream's alert path,
which needs an interface change and is deliberately absent. The close's quiescence bound is what the scenarios
could exercise.

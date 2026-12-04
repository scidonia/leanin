# Multi-chunk read contract

`LeanIn.Net.Tcp.recv` and `LeanIn.Net.Tls.recv` must deliver a response larger than one read in the order the
peer sent it, without a typed I/O error, and never return more bytes than the caller requested. These checks
drive the public API from a temporary downstream client against loopback-only fixtures. Build and run them with

```
nix develop -c bash tests/multi-chunk-read-contract.sh MC1 MC2 MC3 MC4
```

The invocation runs all four large-transfer scenarios and its three supporting controls, reports each case
independently, and continues after a scenario's own `Then` fails. Exit 1 is an asserted behavior failure; a
build, a temporary-client link, a missing or malformed record, and a fixture that never answered are setup
errors with exit 2. A watchdog bounds a hang; it is not an assertion.

The fixture writes exactly 174,947 deterministic payload bytes (`payload[i] = i mod 251`) to one temporary
file, starts a Python-standard-library peer bound only to `127.0.0.1` on an ephemeral port, and sends that
file's bytes. A TCP peer shuts down its write side after the payload; a TLS peer sends the payload as
application data and then a real `close_notify`. The client writes the `ByteArray` values it received, in call
order, to one file, and the runner compares that file with the same payload the peer sent, so the assertion
binds the received stream to the fixture's actual input. The TLS fixture generates its own temporary CA and a
certificate for `IP:127.0.0.1` with the repository's OpenSSL fixture idiom. The typed-error detector control
uses a third inline peer that accepts and then closes abortively. Nothing leaves the loopback interface, and
every case owns a fresh peer and client connection.

## MC1 — TCP response at 65,536 bytes

**Actor:** a temporary downstream Lean TCP client using the public `LeanIn.Net.Tcp` API.

**Given:** the inline loopback peer listens on `127.0.0.1`, sends the exact 174,947-byte deterministic payload
file, then shuts down its write side. The client connects to that listener.

**When:** the client repeatedly calls public `Tcp.recv client 65536` until it receives end-of-stream.

**Then:** no typed I/O error occurs; concatenating the returned `ByteArray` values in call order equals every
byte of the peer's 174,947-byte payload file; and every individual public `Tcp.recv` result has size at most
65,536 bytes.

**Unfixed behavior:** the read reports `ENOBUFS` or the concatenated stream ends incomplete or wrong. That is
this scenario's own `Then`, not a setup, watchdog, or control result. The exhausted read buffer's tail passed
the capacity check while it was empty, so the next submission had a zero-length slice.

**Clock boundary:** these TCP checks read no clock; the socket read carries no deadline.

## MC2 — TCP response at 32,768 bytes

**Actor:** a temporary downstream Lean TCP client using the public `LeanIn.Net.Tcp` API.

**Given:** the inline loopback peer listens on `127.0.0.1`, sends the exact 174,947-byte deterministic payload
file, then shuts down its write side. The client connects to that listener.

**When:** the client repeatedly calls public `Tcp.recv client 32768` until it receives end-of-stream.

**Then:** no typed I/O error occurs; concatenating the returned `ByteArray` values in call order equals every
byte of the peer's 174,947-byte payload file; and every individual public `Tcp.recv` result has size at most
32,768 bytes.

**Unfixed behavior:** the read reports `ENOBUFS` or the concatenated stream ends incomplete or wrong, at this
scenario's own `Then`.

**Clock boundary:** these TCP checks read no clock; the socket read carries no deadline.

## MC3 — TLS plaintext at 65,536 bytes

**Actor:** a temporary downstream Lean TLS client using public `Tcp.connect`, `Tls.start`, and
`LeanIn.Net.Tls.recv`.

**Given:** the inline loopback TLS peer uses the temporary trusted certificate, sends the exact 174,947-byte
deterministic payload file as TLS application data, then sends `close_notify`. The client connects to
`127.0.0.1`, trusts the fixture CA, and starts TLS with the matching IP identity.

**When:** the client repeatedly calls public `LeanIn.Net.Tls.recv stream 65536` until it receives clean
end-of-stream.

**Then:** no typed I/O error occurs; concatenating the returned plaintext `ByteArray` values in call order
equals every byte of the peer's 174,947-byte payload file; and every individual public `LeanIn.Net.Tls.recv`
result has size at most 65,536 bytes. The native TLS pump continues to read ciphertext in its existing
65,536-byte chunks.

**Unfixed behavior:** the scenario's own large-transfer `Then` fails on the TLS pump's typed read error
(including `ENOBUFS`) or on incomplete or wrong concatenated plaintext.

**Clock boundary:** public `Tls.start` necessarily reads `IO.monoMsNow` for its inherent handshake deadline and
offers no injected clock at this boundary. The fixture does not control or synchronize on that clock, and this
scenario makes no timing assertion; its `Then` covers plaintext, typed errors, and per-result limits only. Do
not widen the API or add a test-only clock seam for it.

## MC4 — TLS plaintext at 32,768 bytes

**Actor:** a temporary downstream Lean TLS client using public `Tcp.connect`, `Tls.start`, and
`LeanIn.Net.Tls.recv`.

**Given:** the inline loopback TLS peer uses the temporary trusted certificate, sends the exact 174,947-byte
deterministic payload file as TLS application data, then sends `close_notify`. The client connects to
`127.0.0.1`, trusts the fixture CA, and starts TLS with the matching IP identity.

**When:** the client repeatedly calls public `LeanIn.Net.Tls.recv stream 32768` until it receives clean
end-of-stream.

**Then:** no typed I/O error occurs; concatenating the returned plaintext `ByteArray` values in call order
equals every byte of the peer's 174,947-byte payload file; and every individual public `LeanIn.Net.Tls.recv`
result has size at most 32,768 bytes. This is a plaintext limit; the native TLS pump continues to read
ciphertext in 65,536-byte chunks.

**Unfixed behavior:** the scenario's own large-transfer `Then` fails on the TLS pump's typed read error
(including `ENOBUFS`) or on incomplete or wrong concatenated plaintext.

**Clock boundary:** the same narrow, inherent `Tls.start` handshake-deadline read applies; no assertion or
synchronization depends on elapsed time or a controlled clock.

## C5 — TCP short-stream control

This control runs once inside the same invocation and has no standalone selector. It is a supporting control,
not an independent red claim.

**Actor:** the temporary Lean TCP client.

**Given:** an inline loopback peer sends exactly `tcp-control` (11 bytes) from its temporary input file, then
closes its write side.

**When:** the client repeatedly calls public `Tcp.recv client 4` until end-of-stream.

**Then:** the ordered concatenation equals that same peer input; at least three nonempty successive results are
returned; each result is at most four bytes; and no typed I/O error occurs.

## C6 — TLS short-stream control

This control runs once inside the same invocation and has no standalone selector. It is a supporting control,
not an independent red claim.

**Actor:** the temporary Lean TLS client.

**Given:** an inline loopback TLS peer sends exactly `tls-control` (11 plaintext bytes) from its temporary input
file, then closes with `close_notify`.

**When:** the client connects with the fixture CA and matching IP identity, starts TLS, then repeatedly calls
public `LeanIn.Net.Tls.recv stream 4` until clean end-of-stream.

**Then:** the ordered plaintext concatenation equals that same peer input; at least three nonempty successive
results are returned; each result is at most four bytes; and no typed I/O error occurs.

**Clock boundary:** this control carries the same narrow, inherent `Tls.start` handshake-deadline read as MC3
and MC4; no assertion or synchronization depends on elapsed time or a controlled clock.

## C7 — Typed read-error detector control

This control runs once inside the same invocation and has no standalone selector. It is supporting evidence
that MC1–MC4's no-typed-error clause recognizes the condition whose absence those scenarios assert; it is not
a red and adds no acceptance outcome.

**Actor:** the temporary downstream Lean TCP client using the public `LeanIn.Net.Tcp` API.

**Given:** an inline loopback peer listens on `127.0.0.1`, accepts the client's connection, and closes it
abortively with `SO_LINGER` set to zero, so the kernel sends a reset instead of a clean end of stream.

**When:** the client calls public `Tcp.recv client 65536` and records the actual result the public API
returned.

**Then:** that result is a typed read error — not end-of-stream and not a setup failure — and the same
no-typed-error assertion path MC1–MC4 apply rejects its `error=typed` record. The control passes only when that
actual detector rejection occurs: a record the detector accepts or a clean EOF fails the control, while a
fixture or client setup failure is a setup error with exit 2, never a control result. No record is synthesized,
no error is injected into the driver, and no external service or internal API is used.

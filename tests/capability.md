# Listener, connector and stream-only capability contract

The subject is the capability separation in `LeanIn.Net`: `Listener ε L C` and `Connector ε C` in
`LeanIn.Net.Capability`, beside the connected stream `ConnectedStream ε α` in `LeanIn.Net.Transport`. A listener
binds and accepts, a connector reaches, and a stream consumes; they are independent records, so a transport may
provide all three while a stream-only fake provides `ConnectedStream` alone. The test-only `capabilityTest`
executable is the downstream consumer these scenarios drive. Each mode prints one structured stdout
`capabilityTest|<mode>|key=value|...` record; `tests/capability.sh` parses the named fields into a map and owns
the assertions.

On a fresh checkout, build the test executable before running a scenario:
`nix develop -c lake build capabilityTest`.

Run one scenario with `nix develop -c bash tests/capability.sh CAP1` (likewise `CAP2`), from the repository
root. The script's exit status classifies the run exactly:

| status | classification |
| --- | --- |
| `0` | the scenario passed |
| `1` | the scenario's own `Then` failed: a missing, repeated, malformed or empty `capabilityTest` record or required field is an observable subject outcome, not a setup failure |
| `2` | setup failed: the executable is missing, or the run was invoked with no scenario id or an unknown one |
| `124` | the subject outlived the bounded invocation: the subject watchdog expired |
| `137` | the subject was terminated by `SIGKILL` |

`124` and `137` are neither a `Then` failure nor a setup failure: the subject produced no record to assert
against. The invocation is bounded by `LEANIN_WATCHDOG` seconds (default `60`); that watchdog bounds a hang and
establishes neither timing nor causality.

The fixture parses only the record's `key=value` fields, rejects a field without that form, an empty or malformed
key, and a repeated key, and requires exactly one record line. The executable also emits descriptive
operation-name fields (`listener=`, `connector=` in CAP1) and capability metadata (`capabilities=`, `fields=` in
CAP2); the fixture parses them into the same map but never uses them as evidence. Every asserted field is
bound to its own record value.

## CAP1 — a connector's bytes reach the accepted connection

**Actor:** the `capabilityTest` executable in its `listener-connector` mode.

**Boundary:** the public executable through `nix develop -c bash tests/capability.sh CAP1`; the shell fixture
observes the exit status and stdout. Inside the executable the `Listener` capability binds an ephemeral IPv4
loopback endpoint and reports its bound address, the separate `Connector` capability reaches that address, and
the accepted side is read through `ConnectedStream`. Only local loopback sockets are used.

**Given:** no setup state. The fixed source payload is the UTF-8 text `capability`, ten bytes.

**When:** the caller invokes the mode once.

**Then:** the executable exits 0 and prints exactly one `capabilityTest|listener-connector|...` record, and the
parsed fields satisfy `bound=v4`, a decimal `port` in `1`–`65535`, `sent=10`, `received=10`,
`payload=capability`, `match=yes`, and `close=ok`. The fixture writes the parsed `payload` and the exact source
bytes to separate files and compares them with `cmp`, so the comparison is byte-for-byte; it derives the
expected byte length from those same source bytes and requires both `sent` and `received` to equal it. `sent` is
the count the connector's `ConnectedStream.write` returned, `received` is the accepted side's accumulated read
length, and `payload` is the accepted side's read bytes; a record whose payload differs by any byte, or whose
counts disagree with the source length, fails even while every token is present.

**Why:** a caller that serves and a caller that reaches may be separate capabilities. The accepted connection
must receive exactly the bytes the connector wrote on its handle, and an ephemeral port must be usable through
the address the listener reports.

**Limits:** the exchange is one payload on one loopback connection. The check does not assert how many read
calls the accepted side made, and it uses no operation-name field as evidence. No assertion depends on elapsed
time or on a live-clock deadline.

## CAP2 — a stream-only fake uses `ConnectedStream` and nothing else

**Actor:** the `capabilityTest` executable in its `stream-only` mode.

**Boundary:** the public executable through `nix develop -c bash tests/capability.sh CAP2`; the shell fixture
observes the exit status and stdout. The fake and its state are in process; no socket and no clock is reached.

**Given:** the fake is assigned `ConnectedStream IO.Error Fake` and provides `read`, `write`, `flush` and
`close`, with the optional `recv?` field at its `none` default. Its scripted state starts with the chunks
`abcdefgh` and `ijkl`, a four-byte read cap, and a four-byte write cap, and records its write calls, flush calls and closed state.

**When:** the caller invokes the mode once.

**Then:** the executable exits 0 and prints exactly one `capabilityTest|stream-only|...` record, and the parsed
fields satisfy `read=abcdefghijkl`, `reads=3`, `partial=yes`, `write=hello world`, `writes=3`,
`shortWrite=yes`, `flush=1`, `close=ok`, and `readAfterClose=error`. Those are actual operation results of the
scripted fake: two capped reads concatenate to the twelve scripted bytes in three calls, each of which returned
fewer bytes than requested; the eleven-byte message is accepted in three writes of at most four bytes; the flush
counter is one; and the read after close reports the fake's refusal rather than end of stream or data.

**Why:** a consumer written against `ConnectedStream` alone must be implementable without a listener or a
connector. The successful build that assigns the fake to `ConnectedStream IO.Error Fake` is the structural
evidence that the interface requires no endpoint capability; the scenario's own evidence is the operation
results above, not the record's `capabilities=` or `fields=` metadata.

**Limits:** the fake is deterministic and in process, so the scenario says nothing about a real transport. It
observes counts and returned bytes, not which internal operation a record's descriptive metadata names.

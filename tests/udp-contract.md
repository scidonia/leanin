# UDP datagram contract

The subject is the shared UDP datagram core in `LeanIn.Net.Udp`: a runtime-allocated datagram client opened
with `open`, sending with `sendTo`, receiving with `recvFrom maxSize` (bounded by the caller's `maxSize`) and
closed with `close`. A receive reports the payload's first `maxSize` bytes, the sender's source address, the
sender's actual datagram size and whether the datagram exceeded `maxSize`; silent tail dropping is not
allowed. Datagram delivery, loss and ordering are the kernel's, and no scenario asserts a reliability or
ordering promise.

The scenarios drive the public `controls` executable in its `--udp-contract <scenario>` mode, which uses
`LeanIn.Net.Udp` inside one process with local loopback endpoints only. The fixture is
`tests/udp-contract.sh`:

```bash
nix develop -c bash tests/udp-contract.sh UD1
nix develop -c bash tests/udp-contract.sh UD2
nix develop -c bash tests/udp-contract.sh UD3
nix develop -c bash tests/udp-contract.sh PARSER
```

`PARSER` is a self-test of the record reader alone: it runs no control. Scenario ids come from the driver's
usage string (`UD1`, `UD2`, `UD3`). This pair currently covers the shared datagram core; the pinned datagram
variant's scenarios join the pair with that surface.

## Exit status

| status | classification |
| --- | --- |
| `0` | the scenario passed |
| `1` | the scenario's own `Then` failed: a required field is missing or empty, a value reports the other outcome, a payload is not bound to its own hex length, a relation between fields does not hold, or a required error voice does not match the exact closed-handle sentence |
| `2` | setup only: no scenario id or an unknown one, the controls executable did not run or did not print its baseline header, no record line or more than one, a malformed record field, a premise the scenario cannot express, or a same-run detector control that failed to fire |
| `3` | the intended public route is absent at this revision — reserved for the pinned-route probe; UD1–UD3 drive the public controls mode directly and never exit 3 |
| `124` | the subject outlived the bounded invocation (watchdog expiry; neither `Then` nor setup) |
| `137` | the subject was terminated by `SIGKILL` (neither `Then` nor setup) |

The invocation runs under an external `timeout` (`LEANIN_WATCHDOG`, default 60 seconds). The bound turns a hang
into a reported outcome; it does not assert anything about a clock or elapsed time. A scenario reaches no
external network, no external peer process, no language model and no live clock: every endpoint is a
same-process loopback UDP socket, and the receive is armed before the send it observes is submitted.

## Output grammar

Each control prints the baseline header `controls for the bridge axioms` and exactly one record line:

```
record:udp|case=<scenario>|<key>=<value>|...
```

Fields are joined by `|` with no trailing `|`, each key present exactly once. The fixture selects lines with
the exact prefix `record:udp|case=<scenario>|`; zero lines or more than one is a setup condition (exit `2`).
`parse_record` rejects a segment without `=`, an empty or malformed key and a repeated key; `require_field`
rejects a missing or empty required field as the scenario's own `Then` (exit `1`). Every asserted value is
bound to its own named field, and a byte payload is compared as hexadecimal with its length derived from that
field's own byte count (`assert_hex_len` / `hex_len_ok`), never retyped.

## Shared base observation (Reachability: new surface, UD1–UD3)

The nominated base is `854e362edb1e89d7e9318335ea93c66afa296386`. The intended boundary is absent at that base
under any name: `git grep -n "uv_udp" -- c/netuv.c` has no match (the shim has no UDP family); no
`LeanIn/Net/Udp.lean` exists and `git grep -in "datagram\|recvfrom\|sendto\|SOCK_DGRAM" -- LeanIn/ c/` has no
match; there is no `--udp-contract` mode in `LeanIn/Test/Control.lean` and no `tests/udp-contract.*` files.
The equivalent-exposure detectors carry their affirmative controls at the same base: the same instruments find
`uv_tcp_` in `c/netuv.c`, `connectPinned` in `LeanIn/Runtime/Io.lean` and `stream`/`Client` in
`LeanIn/Net/Tcp.lean`, so a zero is absence rather than a null detector. At the base an invocation of
`controls --udp-contract UD1` is a setup condition (unknown selector, no `record:udp` line), which is neither a
red nor a pass; no reconstructed cut and no waiver is used, and the approved contracts are pinned green on the
final bytes.

## Shared mock shape

No external system is reached. UD1 and UD2 open two `LeanIn.Net.Udp.Client` handles in one controls process,
both bound on `127.0.0.1` with an ephemeral port; the receiver's `recvFrom` is armed before the sender submits
the observed datagram, and each receives from no other peer. UD3 opens one bound loopback client, performs one
live send and one live `localAddr` observation, closes it, then submits the closed operations. The process's
single carrier loop is the executor loop created by the controls mode.

## UD1 — a datagram submitted by a bound client arrives at its loopback peer intact and with the sender's endpoint

**Actor:** a caller of `LeanIn.Net.Udp` driving the public `controls` executable at `--udp-contract UD1`.

**Boundary:** the public controls-mode record line `record:udp|case=UD1|…`, the external observation of the
datagram client; the Lean code behind it is the subject.

**Given:** two `Client` handles opened (bound) on `127.0.0.1` ephemeral endpoints in one controls process; the
receiver's `recvFrom 64` is armed before the sender submits.

**When:** the sender submits one `sendTo` of a fixed non-trivial payload to `receiver.localAddr`, and the
receiver completes one `recvFrom`.

**Then:** the record reports `recv=some`, `failureVoice=none`, `payloadHex` byte-identical to the submitted
`sentPayloadHex` and `payloadLen` equal to the sender's byte count, both lengths derived from their own hex
fields; `srcHost` and `srcPort` equal the sender's own bound `senderHost` and `senderPort`, with `senderHost`
loopback `127.0.0.1` and `senderPort` a decimal port; `truncated=false`; and `datagramSize` equal to the
payload's byte count.

**Why:** the allocating receive path and the source-address binding are the family's headline promise; binding
the sender's actual endpoint and the payload byte count from the record's own fields fails on a reversed
direction, a retyped count, or the wrong source endpoint.

**Fields bound:** `recv`, `failureVoice`, `sentPayloadHex`, `sentPayloadLen`, `payloadHex`, `payloadLen`,
`srcHost`, `srcPort`, `senderHost`, `senderPort`, `truncated`, `datagramSize`.

**Same-run detector controls:** `hex_len_ok` accepts a well-formed length and rejects wrong and odd lengths;
`hex_equal_ok` accepts equal payloads and rejects a mismatched one; `field_is_false` accepts `false` and rejects
`true`; `field_is_none` accepts `none` and rejects a failure reading. A control that fails to fire is setup
(exit `2`), never a `Then`.

**Base observation:** new surface at `854e362`; see the shared base observation above.

## UD2 — an oversized datagram reports truncation honestly, with the sender's actual size

**Actor:** a caller of `LeanIn.Net.Udp` driving `controls --udp-contract UD2`.

**Boundary:** the public controls-mode record line `record:udp|case=UD2|…`.

**Given:** two bound loopback clients; the receiver arms `recvFrom 8` with `maxSize` strictly smaller than the
sender's fixed 40-byte payload, before the send is submitted.

**When:** the sender submits one 40-byte datagram; the receiver completes one `recvFrom`.

**Then:** the record reports `recv=some`, `failureVoice=none`, `truncated=true`, `payloadLen` equal to
`maxSize` (8) and to the byte count of `payloadHex`, `payloadHex` a prefix of the submitted `sentPayloadHex`,
`maxSize` strictly smaller than the sender's `sentPayloadLen`, and `datagramSize` equal to the sender's actual
byte count `sentPayloadLen` and strictly greater than `maxSize`; the source fields equal the sender's bound
endpoint as in UD1. A record reporting `truncated=false`, a `datagramSize` equal to `maxSize`, or a payload
prefix that differs from the sender's bytes fails the `Then`.

**Why:** silent tail dropping is a near-silent failure; the caller must be able to observe that bytes were
lost and how many the sender sent, rather than a truncated copy claiming to be complete.

**Fields bound:** `recv`, `failureVoice`, `sentPayloadHex`, `sentPayloadLen`, `maxSize`, `payloadHex`,
`payloadLen`, `srcHost`, `srcPort`, `senderHost`, `senderPort`, `truncated`, `datagramSize`.

**Same-run detector controls:** `hex_len_ok`, `prefix_ok` (accepts a true prefix, rejects a non-prefix),
`field_is_true` (accepts `true`, rejects `false`) and `field_is_none` all carry positive and negative
controls in the same invocation; a control that fails to fire is setup (exit `2`).

**Base observation:** new surface at `854e362`; see the shared base observation above.

## UD3 — a closed socket fails loudly, not silently

**Actor:** a caller of `LeanIn.Net.Udp` driving `controls --udp-contract UD3`.

**Boundary:** the public controls-mode record line `record:udp|case=UD3|…`.

**Given:** one bound loopback client; a live `sendTo` and `localAddr` are recorded before `close`, and `close`
has settled before the closed operations.

**When:** the caller submits `sendTo`, then `recvFrom 64`, then reads `localAddr` on the closed handle.

**Then:** every closed operation reports `result=error` with the exact per-operation refusal sentence parsed
from its own field (`Udp.Client: sendTo: the socket is closed`, `Udp.Client: recvFrom: the socket is closed`,
`Udp.Client: localAddr: the socket is closed`); the whole sentence is anchored, so a near-miss, another
operation's voice or a missing closed-state phrase fails; `recvResult` is not `none` and no closed operation is
reported as a live success. The pre-close live observations are the affirmative control in the same record: the
live `sendTo` and `localAddr` report `ok` with voice `none`, and the same success/refusal detector rejects the
closed outcomes. `liveLocalHost` is loopback `127.0.0.1` and `liveLocalPort` a decimal port.

**Why:** a closed datagram endpoint that pretends to succeed would silently discard the caller's datagrams; the
refusal must name the operation and the closed state.

**Fields bound:** `liveSendResult`, `liveSendVoice`, `liveLocalResult`, `liveLocalVoice`, `liveLocalHost`,
`liveLocalPort`, `sendResult`, `sendVoice`, `recvResult`, `recvVoice`, `localResult`, `localVoice`,
`failureVoice`.

**Same-run detector controls:** `closed_voice_parse` accepts each of the three exact sentences and rejects
another operation's voice and a near-miss sentence; `closed_refusal_ok` rejects a success result and a `none`
result; `live_success_ok` accepts the live success reading and rejects the closed refusal. A control that
fails to fire is setup (exit `2`).

**Base observation:** new surface at `854e362`; see the shared base observation above.

## PARSER — record-reader self-test

`nix develop -c bash tests/udp-contract.sh PARSER` runs the record reader without any control. It requires a
well-formed `record:udp|case=UD1|…` line to parse with its required fields and payload length accepted, and
requires each of a field without `=`, a malformed key, a repeated key, a near-miss record prefix, a record
without fields, a missing required field and a payload-length mismatch to be rejected with the `Then` status
`1`. A reader that fails to reject a defective record is setup (exit `2`), never a pass.

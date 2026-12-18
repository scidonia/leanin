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
nix develop -c bash tests/udp-contract.sh UD4
nix develop -c bash tests/udp-contract.sh UD5
nix develop -c bash tests/udp-contract.sh PARSER
```

`PARSER` is a self-test of the record reader alone: it runs no control. Scenario ids come from the drivers'
usage strings (`UD1`–`UD3` from `controls --udp-contract`, `UD4`–`UD5` from the temporary native driver's
`<UD4|UD5>` selector). UD1–UD3 cover the shared datagram core at the public `controls` mode; UD4–UD5 cover the
pinned datagram client through the pinned-idiom route probe and temporary native driver described below.

## Exit status

| status | classification |
| --- | --- |
| `0` | the scenario passed |
| `1` | the scenario's own `Then` failed: a required field is missing or empty, a value reports the other outcome, a payload is not bound to its own hex length, a relation between fields does not hold, or a required error voice does not match the exact closed-handle sentence |
| `2` | setup only: no scenario id or an unknown one, the controls executable did not run or did not print its baseline header, no record line or more than one, a malformed record field, a premise the scenario cannot express, or a same-run detector control that failed to fire |
| `3` | the intended public route is absent at this revision — the pinned-route probe of UD4/UD5 reports the absent module or absent pinned route names; UD1–UD3 drive the public controls mode directly and never exit 3 |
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

## Pinned-idiom fixture (UD4–UD5)

UD4 and UD5 use the pinned-idiom fixture from `tests/uds-pinned-contract.sh`: the fixture first compiles a
route probe that names `LeanIn.Net.Udp.PinnedClient` and its operations (`open`, `sendTo`, `recvFrom`,
`close`, `localAddr`). The probe runs before the object-facet build and the temporary driver link; the exact
absent-module or absent-route diagnostics report the intended public route absent at this revision (status
`3`), and any other diagnostic is setup (status `2`). Once the probe accepts the route, the fixture builds the
`LeanIn.Net.Udp` object facet alongside the existing `tcpClient` target, compiles a temporary native driver
from stdin against the built tree (loading the built interpreter library for `AtomicUInt64`), and links it
through the `tcpClient` link response file after removing that executable's own root object and appending the
UDP module's object. No tracked executable and no Lake target is added. The driver prints exactly one
`record:udp|case=UD4|…` or `record:udp|case=UD5|…` line on stdout; the fixture reads it with `parse_record` and
binds every assertion to the record's own named field. A driver exit of `0` is the only one whose record is
asserted; `124` and `137` are reported apart as watchdog expiry and SIGKILL, `2` is the driver's own fixture
setup failure, and any other exit produced no classified record and is setup.

Both scenarios drive local loopback only and reach no external peer or network service: the two
`LeanIn.Net.Udp.PinnedClient` handles live in the driver process, pinned to the executor's worker lanes, and
the receive is armed before the send it observes is submitted. No assertion reads a live clock; a watchdog
only bounds the invocation. UD4 parses the record's round-trip fields and its owner-lane fields; UD5 parses
the per-operation owner-refusal sentence with the `lane_refusal_parse` idiom (the same anchored sentence
shape as the UDS pinned contract) so the voice, the attempt worker index, the owner worker index and the whole
sentence are bound.

## Slice-2 base observation (Reachability: new surface, UD4–UD5)

UD4 and UD5 share the base observation at `854e362edb1e89d7e9318335ea93c66afa296386` recorded above: the
intended boundary is absent under any name, with the equivalent-exposure detectors and their affirmative
controls green. They additionally re-observe at slice 2's own pre-state, after slice 1 has landed: the
pinned-idiom route probe reports status `3` because the pinned datagram route names are absent while the
shared `LeanIn.Net.Udp` core now exists, so the pinned boundary's absence is distinguished from the shared
core's presence. No reconstructed cut or waiver is used, and the approved contracts are pinned green on the
final bytes.

## Shared mock shape (UD4–UD5)

No external system is reached. UD4 and UD5 open two `LeanIn.Net.Udp.PinnedClient` handles inside the temporary
native driver, pinned to the executor's worker lanes, both bound on `127.0.0.1` with ephemeral ports; the
receiver's `recvFrom 64` is armed before the send it observes is submitted, and each receives from no other
peer. UD5 adds an off-owner attempt on another worker of the same executor and an owner-lane control send to
the same receiver, ordered without a clock: the receive is armed first, the off-owner attempt refuses without
submitting, then the owner control send delivers the one datagram the receive observes.

## UD4 — a pinned datagram client delivers on its owner lane

**Actor:** the temporary native driver compiled against the built tree (the `uds-pinned-contract.sh` idiom:
link objects from stdin through the `tcpClient` link response file, no tracked executable, no Lake target),
driving `LeanIn.Net.Udp.PinnedClient`.

**Boundary:** the pinned route itself — `PinnedClient` opened on a pinned worker lane, completions delivered
on that one dispatch lane regardless of which thread submitted them (the QUIC-consumer shape Q7 names).

**Given:** the route probe accepted the pinned route names (any other probe diagnostic is setup, exit `2`);
the driver pinned the client's operations to one executor worker (worker `0`); two pinned clients are bound on
loopback; the receive is armed before the send.

**When:** the driver submits one `sendTo` from one pinned client to the other and completes one `recvFrom`.

**Then:** the driver's single record reports the round-trip fields as UD1 (`recv=some`, `failureVoice=none`,
`payloadHex` byte-identical to `sentPayloadHex` with both lengths bound to their own hex fields, `srcHost` /
`srcPort` equal to the sender's bound `senderHost` / `senderPort`, `truncated=false`, `datagramSize` equal to
the payload byte count) **and** the owner-lane fields: `ownerWorker` is the pinned owner worker index observed
on the opening step and `deliverWorker` is the worker index observed when the receive completion resumes the
driver, both bound as decimal integers and equal (`deliverWorker = ownerWorker = 0`), with no `foreignLane`
field in the record.

**Why:** Q7 — the pinned variant exists because one dispatch lane seeing all completions is the consumer's
architecture; this pins that shape on datagrams, and binding both worker indexes as integers rejects a token
or a foreign-lane delivery.

**Fields bound:** `recv`, `failureVoice`, `sentPayloadHex`, `sentPayloadLen`, `payloadHex`, `payloadLen`,
`srcHost`, `srcPort`, `senderHost`, `senderPort`, `truncated`, `datagramSize`, `ownerWorker`, `deliverWorker`.

**Same-run detector controls:** `hex_len_ok`, `hex_equal_ok`, `field_is_false`, `field_is_none` and
`is_decimal` each carry positive and negative controls in the same invocation; the absence detector
`field_absent_ok` accepts a synthetic record without `foreignLane` and rejects the same record carrying
`foreignLane=1`. A control that fails to fire is setup (exit `2`), never a `Then`.

**Base observation:** see the slice-2 base observation above (shared base at `854e362` plus the status-`3`
probe at slice 2's pre-state).

## UD5 — a pinned datagram operation off its owner lane refuses with its exact voice

**Actor:** the same temporary native driver, now firing one pinned datagram operation from a step whose lane
is not the owner (another worker of the same executor, worker `1`).

**Boundary:** the owner gate at the public pinned route — the refusal the operation itself reports.

**Given:** as UD4; the off-owner step fires on another worker of the same executor and carries no owner-stop
capability for the operation's owner lane.

**When:** the off-owner step submits one pinned datagram operation (`sendTo` with the attempt payload) to the
armed receiver.

**Then:** the operation refuses with the exact per-operation owner-refusal sentence in the established shape
(`Udp.PinnedClient.sendTo: the step is firing on worker 1, not the client's owner worker 0 (or it is on another
executor); run the operation on the client's owner lane`), parsed by `lane_refusal_parse` so the voice, the
attempt worker index and the owner worker index
are all bound and equal to the record's `foreignLane` and `ownerWorker` fields; `sendResult=error` and the
whole sentence is anchored. The driver then completes an owner-lane control round-trip on the same armed
receiver and reports no delivery for the refused attempt: the received `payloadHex` is byte-identical to the
control `sentPayloadHex` and differs from `attemptPayloadHex`, with every length derived from its own hex
field, `truncated=false`, `datagramSize` equal to the control payload length, and the source equal to the
sender's bound endpoint. The detector's control in the same run rejects synthetic defective sentences (wrong
operation voice, missing owner index, near-miss trailing period) and accepts the well-formed sentence for each
of the three operation voices.

**Why:** the pinned surface's safety promise — a foreign lane must never deliver or observe another lane's
datagram state.

**Fields bound:** `recv`, `failureVoice`, `sentPayloadHex`, `sentPayloadLen`, `payloadHex`, `payloadLen`,
`attemptPayloadHex`, `attemptPayloadLen`, `srcHost`, `srcPort`, `senderHost`, `senderPort`, `truncated`,
`datagramSize`, `ownerWorker`, `foreignLane`, `sendResult`, `sendVoice`, `deliverWorker`.

**Same-run detector controls:** `lane_refusal_parse` accepts each of the exact `sendTo`, `recvFrom` and
`close` sentences with bound attempt and owner indexes and rejects another operation's voice, a sentence
missing the owner index and a near-miss sentence; `hex_len_ok`, `hex_equal_ok`, `field_is_false`,
`field_is_none` and `is_decimal` carry their positive and negative controls in the same run. A control that
fails to fire is setup (exit `2`), never a `Then`.

**Base observation:** see the slice-2 base observation above (shared base at `854e362` plus the status-`3`
probe at slice 2's pre-state).

## Slice-1 controlled datagram client (UD6–UD10)

The controlled receive surface is `LeanIn.Net.Udp.RecvFromControls` (`maxSize`, optional `deadline` on an
explicit `Runtime.Clock`, optional `stop` handle) and `LeanIn.Net.Udp.Client.recvFromWith?`, whose typed outcome
is `Task.EAsync LeanIn.Net.Error RecvFrom`. UD6–UD10 drive it through a separate temporary native driver
compiled from stdin with the same route-probe, object-facet and link idiom as UD4–UD5 (local loopback only,
`HarnessClock` virtual time, no live clock, no external peer or network service). The fixture is
`tests/udp-contract.sh`:

```bash
nix develop -c bash tests/udp-contract.sh UD6
nix develop -c bash tests/udp-contract.sh UD7
nix develop -c bash tests/udp-contract.sh UD8
nix develop -c bash tests/udp-contract.sh UD9
nix develop -c bash tests/udp-contract.sh UD10
```

Scenario ids come from the temporary controlled driver's `<UD6|UD7|UD8|UD9|UD10>` selector. `UD6`–`UD10` cover
the controlled `Client` receive under virtual time; the pinned controlled receive is outside this set.

### Shared base observation (Reachability: new surface, UD6–UD10)

The nominated base is `f20f288c34d7df6b8805f9b8815e89ee07f7d618`. At that base `LeanIn/Net/Udp.lean` declares
`RecvFrom` with only `payload`, `source`, `datagramSize` and `truncated`, and `Client.recvFrom` takes only
`maxSize : Nat` (the pinned `PinnedClient.recvFrom` likewise takes only `maxSize`). The intended boundary is
absent at that base under any name:

- **Absence evidence.** The fixture's controlled-route probe names `LeanIn.Net.Udp.RecvFromControls` and
  `LeanIn.Net.Udp.Client.recvFromWith?`. At the base it fails elaboration with unknown identifier/constant
  diagnostics for those names, prints that the controlled public route is absent, and exits `3` before any
  record or driver is produced. Each of UD6–UD10 has `Reachability: new surface` at that base and no pre-fix
  record to assert.
- **Detector-validity control.** In the same base invocation the companion legacy probe names the present
  `LeanIn.Net.Udp.RecvFrom` and `LeanIn.Net.Udp.Client.recvFrom` and compiles green with the exact same
  `lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c` invocation (the same object-facet/dynlib
  prerequisites as the UD4/UD5 probe), so the absence reading comes from the absent names rather than a broken
  compiler, module or probe.
- **Equivalent-exposure check.** `git grep -inE "recvFromWith|RecvFromControls|recvWith|deadline" f20f288 -- LeanIn/Net/Udp.lean`
  has zero matches; the base `stop` hits are owner-stop/close-waiter semantics rather than a receive
  deadline/stop control; both receive entry points accept only `maxSize`. There is no equivalent controlled
  receive under another name.

No reconstructed cut and no waiver is used; the approved contracts are pinned green on the final bytes.

### Shared contract shape and mock shape (UD6–UD10)

**Actor and boundary.** A public Lean caller in the temporary native driver process, using only
`LeanIn.Net.Udp.Client`, `LeanIn.Net.Udp.RecvFromControls`, `LeanIn.Net.Udp.RecvFrom`,
`LeanIn.Runtime.HarnessClock`/`HarnessClock.clock`, public `Task.Task` fields and `Task.Task.cancel`,
`Task.Join.resolveFirst`/`Join.waiterCount`/`Join.value?`, `Task.Cancel.isSet`, and public
`Task.Async`/`EAsync` await and spawn. The boundary is the driver's single `record:udp|case=<UDn>|...` stdout
line and exit status, read by `parse_record`; every assertion binds its own named fields. No private field,
internal counter or hook is read.

**Driver and fixture shape.** UD6–UD10 add a controlled-route probe before a temporary driver compiled from
stdin against the built tree and linked through the existing `tcpClient` link response file with the UDP module
object appended; no tracked executable and no Lake target is added. The driver prints exactly one
`record:udp|case=<UDn>|...` line and exits `0`; `124` and `137` are reported apart as watchdog expiry and
SIGKILL, `2` is setup, and an absent controlled route at the probe exits `3`. `failureVoice` is `none` on
success and carries the escaped error detail on an unexpected driver failure.

**Mock shape.** No external system, network service, external peer, language model or live clock is reached.
Each invocation uses one fresh `Runtime.HarnessClock` with `HarnessClock.clock` virtual time and two same-process
local loopback `Client` handles bound on `127.0.0.1` ephemeral ports (fresh handles per episode where the
scenario states). No `Clock.live`, live-clock assertion or wall-time sleep is used; `HarnessClock.advance` is
the only clock motion for expiry. A controlled receive is armed (spawned, readiness registered, retained reader
started) before the sender submits the observed datagram, and the reader submits its native receive before the
send. Datagrams are sent only after arming or after the stop/deadline result as each scenario states, with
distinct payloads so no loss or duplicate is bound by UDP ordering between queued sends.

**Same-run detector controls.** `net_ok_outcome` accepts `ok` with `errorKind=none` and rejects an error reading
and another kind; `net_error_outcome <kind>` accepts `error` with that exact kind and rejects another kind or
`ok`; `settlement_count_ok` accepts `1` and rejects `0`, `2` and non-decimal values; `pending_armed_ok` accepts
`1` and rejects `0` and `2`; `pending_zero_ok` accepts `0` and rejects `1`; `waiter_armed_ok` accepts `1` and
rejects `0` and `2`; `waiter_cleared_ok` accepts `0` and rejects `1`; `busy_voice_ok` accepts the exact busy
sentence and rejects a near-miss or closed voice; `busy_refusal_ok` accepts `error` with that exact voice and
rejects `ok`, `some` and another voice. Existing helpers `hex_len_ok`, `hex_equal_ok`, `prefix_ok`,
`field_is_true`, `field_is_false`, `field_is_none`, `is_decimal`, `closed_voice_parse`, `closed_refusal_ok`
and `live_success_ok` are reused. Each `UDn_detector_control` runs every helper it calls with positive and
negative synthetic inputs; a control that fails to fire is setup (exit `2`), never a `Then`.

## UD6 — a controlled receive returns typed data with honest fields, slicing, zero cap and monadic await

**Actor:** a public Lean caller in the temporary native driver driving `LeanIn.Net.Udp.Client.recvFromWith?`
on a loopback client and `HarnessClock.clock` (all controls `deadline = none`, `stop = none`).

**Boundary:** the `record:udp|case=UD6|...` line of the temporary native driver; the public controlled result
and its `RecvFrom` fields are the subject.

**Given:** a fresh `HarnessClock` and two `Client` handles bound on `127.0.0.1` ephemeral endpoints in the
driver process; each controlled receive is armed before its send is submitted, and each result is awaited through
the public monadic / `Task.Async.await` path.

**When:** the driver runs four episodes in one process, awaiting each before the next send: a `maxSize=64`
receive of payload P1; a `maxSize=8` receive of the 40-byte payload P2; a `maxSize=0` receive of the non-empty
payload P0; and a spawned computation whose body invokes `Client.recvFromWith?` with `maxSize=64` and whose
handle is awaited through `Task.Async.await` while payload P4 is sent.

**Then:** the single record reports `failureVoice=none` and, for the exact episode, `exactOutcome=ok`,
`exactErrorKind=none`, `exactCount=1`, `exactPayloadHex` byte-identical to `exactSentPayloadHex` with both
lengths derived from their own hex fields, `exactPayloadLen` equal to `exactSentPayloadLen`,
`exactSrcHost`/`exactSrcPort` equal to `exactSenderHost`/`exactSenderPort` (`exactSenderHost=127.0.0.1` and
decimal `exactSenderPort`), `exactDatagramSize` equal to the payload byte count and `exactTruncated=false`. For
the slice episode: `sliceOutcome=ok`, `sliceErrorKind=none`, `sliceCount=1`, `sliceMaxSize=8`,
`slicePayloadLen` equal to `sliceMaxSize` and to the byte count of `slicePayloadHex`, `slicePayloadHex` a prefix
of `sliceSentPayloadHex`, `sliceSentPayloadLen > sliceMaxSize`, `sliceDatagramSize` equal to
`sliceSentPayloadLen` and greater than `sliceMaxSize`, `sliceTruncated=true`, and source fields equal to the
sender's bound endpoint. For the zero-cap episode: `zeroOutcome=ok`, `zeroErrorKind=none`, `zeroCount=1`,
`zeroMaxSize=0`, `zeroPayloadEmpty=true`, `zeroPayloadLen=0`, `zeroSentPayloadLen > 0`, `zeroDatagramSize` equal
to `zeroSentPayloadLen`, `zeroTruncated=true`, and source fields equal to the sender's bound endpoint. For the
monadic episode: `monadicOutcome=ok`, `monadicErrorKind=none`, `monadicCount=1` and the same bound payload,
length, source, `datagramSize` and `truncated=false` relations. A `none`/error rendering, a non-prefix, a wrong
length, `truncated=false`, or `datagramSize=maxSize` fails the `Then`.

**Why:** typed controlled data must keep the full-cap retained datagram's honest size and truncation under any
per-call bound, including zero, and the monadic await path must return the same fields.

**Fields bound:** `failureVoice`, `exactOutcome`, `exactErrorKind`, `exactCount`, `exactSentPayloadHex`,
`exactSentPayloadLen`, `exactPayloadHex`, `exactPayloadLen`, `exactSrcHost`, `exactSrcPort`, `exactSenderHost`,
`exactSenderPort`, `exactDatagramSize`, `exactTruncated`, `sliceMaxSize`, `sliceOutcome`, `sliceErrorKind`,
`sliceCount`, `sliceSentPayloadHex`, `sliceSentPayloadLen`, `slicePayloadHex`, `slicePayloadLen`, `sliceSrcHost`,
`sliceSrcPort`, `sliceSenderHost`, `sliceSenderPort`, `sliceDatagramSize`, `sliceTruncated`, `zeroMaxSize`,
`zeroOutcome`, `zeroErrorKind`, `zeroCount`, `zeroSentPayloadHex`, `zeroSentPayloadLen`, `zeroPayloadEmpty`,
`zeroPayloadLen`, `zeroSrcHost`, `zeroSrcPort`, `zeroSenderHost`, `zeroSenderPort`, `zeroDatagramSize`,
`zeroTruncated`, `monadicOutcome`, `monadicErrorKind`, `monadicCount`, `monadicSentPayloadHex`,
`monadicSentPayloadLen`, `monadicPayloadHex`, `monadicPayloadLen`, `monadicSrcHost`, `monadicSrcPort`,
`monadicSenderHost`, `monadicSenderPort`, `monadicDatagramSize`, `monadicTruncated`.

**Same-run detector controls:** `hex_len_ok`, `hex_equal_ok`, `prefix_ok`, `field_is_false`, `field_is_true`,
`field_is_none`, `is_decimal`, `net_ok_outcome` and `settlement_count_ok` each with positive and negative
controls in the same invocation; failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared controlled-receive base observation above (controlled-route probe unknown identifiers at base; legacy
probe and equivalent-exposure checks green).

**Mock shape:** shared loopback and `HarnessClock` mock above: two same-process `127.0.0.1` ephemeral `Client`
handles inside the temporary driver, fresh `HarnessClock`, no deadline armed in this scenario, no live clock,
network or external peer. Controlled receive is armed before each send; each result is awaited through the
public monadic / `Task.Async.await` path.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD6`.

## UD7 — a HarnessClock deadline wins, retires its timer on early data, and leaves the socket usable

**Actor:** a public Lean caller in the temporary native driver driving `Client.recvFromWith?` with an explicit
`HarnessClock.clock`: one episode with `deadline=some 1000ms` and no datagram, an episode with `deadline=none`,
and an episode where data wins before a `deadline=some 1000ms` expires.

**Boundary:** the `record:udp|case=UD7|...` line; deadline `.error .deadline`, eager timer retirement, no timer
for `deadline=none`, and post-deadline delivery are the subject.

**Given:** one fresh `HarnessClock` and a loopback client pair reused across the three episodes in the driver
process; each receive is armed before its scripted send or clock advance.

**When:** (1) the driver arms a receive with `maxSize=64`, `deadline=some 1000ms`, `stop=none`, records
`HarnessClock.pending` while parked, calls `HarnessClock.advance` once and awaits the result; (2) after expiry it
arms a receive with `deadline=none`, records pending while parked, sends payload D1 and awaits it; (3) it arms a
receive with `deadline=some 1000ms`, records pending while parked, sends payload D2 so data wins, awaits it,
reads pending again, then calls `HarnessClock.advance` once more.

**Then:** `failureVoice=none`; the expiry episode reports `expiryPendArmed=1`, `expiryAdvance=true`,
`expiryOutcome=error`, `expiryErrorKind=deadline` (never `ok`/`none`/`cancelled`), `expiryCount=1`,
`expiryPendAfter=0`, and `expiryCountFinal=1` after the later datagram; the after-deadline episode reports
`afterDeadlinePendWhileArmed=0` (same-run negative beside `expiryPendArmed=1`), `afterDeadlineOutcome=ok`,
`afterDeadlineErrorKind=none`, bound `afterDeadlinePayloadHex`/`Len` equal to
`afterDeadlineSentPayloadHex`/`Len` with lengths derived from their own hex fields, source equal to the
sender's bound endpoint, `afterDeadlineDatagramSize` equal to `afterDeadlineSentPayloadLen`,
`afterDeadlineTruncated=false` and `afterDeadlinePendAfter=0`; the early episode reports `earlyPendArmed=1`,
`earlyOutcome=ok`, `earlyErrorKind=none`, `earlyCount=1`, the same bound payload/source/datagram relations with
`earlyTruncated=false`, `earlyPendAfter=0` and `earlyAdvanceAfterWin=false`. A lingering timer would leave
pending `1` and advance `true` and fails the `Then`.

**Why:** a per-call deadline must expire on the supplied virtual clock, arm no timer when absent, and retire its
timer eagerly when data wins so no timer survives to fire later.

**Fields bound:** `failureVoice`, `expiryPendArmed`, `expiryAdvance`, `expiryOutcome`, `expiryErrorKind`,
`expiryCount`, `expiryPendAfter`, `expiryCountFinal`, `afterDeadlinePendWhileArmed`,
`afterDeadlineSentPayloadHex`, `afterDeadlineSentPayloadLen`, `afterDeadlineOutcome`, `afterDeadlineErrorKind`,
`afterDeadlinePayloadHex`, `afterDeadlinePayloadLen`, `afterDeadlineSrcHost`, `afterDeadlineSrcPort`,
`afterDeadlineSenderHost`, `afterDeadlineSenderPort`, `afterDeadlineDatagramSize`, `afterDeadlineTruncated`,
`afterDeadlinePendAfter`, `earlyPendArmed`, `earlySentPayloadHex`, `earlySentPayloadLen`, `earlyOutcome`,
`earlyErrorKind`, `earlyCount`, `earlyPayloadHex`, `earlyPayloadLen`, `earlySrcHost`, `earlySrcPort`,
`earlySenderHost`, `earlySenderPort`, `earlyDatagramSize`, `earlyTruncated`, `earlyPendAfter`,
`earlyAdvanceAfterWin`.

**Same-run detector controls:** `net_ok_outcome`, `net_error_outcome deadline`, `settlement_count_ok`,
`pending_armed_ok`, `pending_zero_ok`, `field_is_true`, `field_is_false`, `hex_len_ok`, `hex_equal_ok`,
`prefix_ok`, `field_is_none` and `is_decimal` each with positive and negative controls in the same invocation;
failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared controlled-receive base observation above.

**Mock shape:** shared loopback and `HarnessClock` mock above: two `127.0.0.1` ephemeral clients, explicit
`HarnessClock.clock`, virtual time advanced only by `HarnessClock.advance`; no live clock, external network or
language model. Receive armed before each send; timer pending observed through public `HarnessClock.pending`.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD7`.

## UD8 — stop ends only the wait; token and cell firing preserve the next datagram and clean up observers/timers

**Actor:** a public Lean caller in the temporary native driver driving `Client.recvFromWith?` with a
caller-owned public `Task.Task Unit` stop handle, firing the stop token plus cell path and the cell-only path
against loopback clients under `HarnessClock`.

**Boundary:** the `record:udp|case=UD8|...` line; `.error .cancelled`, observer and timer cleanup, and no-loss
delivery on the next controlled and legacy receives are the subject.

**Given:** one fresh `HarnessClock` per invocation and fresh loopback client handles per episode; each stop
handle is a public `Task.Task.mk cell token` built from fresh `Task.Join` and `Task.Cancel`; each controlled
receive is armed before the stop fires.

**When:** (1) the driver arms a controlled receive with `maxSize=64`, `deadline=some 1000ms`, `stop=some stop1`,
records pending and `Join.waiterCount stop1.cell` while parked, fires the stop through public
`Task.Task.cancel stop1 push ()`, awaits the result, records pending, waiter count and an advance, then arms the
next controlled receive (`deadline=none`, `stop=none`), records pending while parked, sends payload S1 only after
the stop result, awaits it, sends distinct payload S2 and runs one public legacy `Client.recvFrom 64`. (2) On
fresh handles it builds stop2 from fresh `Join`/`Cancel`, arms a controlled receive with `maxSize=64`,
`deadline=none`, `stop=some stop2`, records pending and waiter count while parked, fires through public
`Task.Join.resolveFirst stop2.cell push ()` without setting the token, awaits the result, then sends payload S3
and runs one public legacy `Client.recvFrom 64`.

**Then:** `failureVoice=none`. Episode 1: `tokPendArmed=1`, `tokWaiterArmed=1`, `tokTokenSetAfter=true`,
`tokOutcome=error`, `tokErrorKind=cancelled` (never deadline/closed), `tokCount=1`, `tokPendAfter=0`,
`tokWaiterAfter=0`, `tokAdvanceAfterStop=false`, `tokCountFinal=1`; the next controlled receive reports
`tokNextPendWhileArmed=0`, `tokNextOutcome=ok`, `tokNextErrorKind=none`, bound `tokNextPayloadHex`/`Len` equal
to `tokNextSentPayloadHex`/`Len`, source equal to the sender's bound endpoint, `tokNextDatagramSize` equal to
`tokNextSentPayloadLen`, `tokNextTruncated=false`; the legacy receive reports `tokLegacyRecv=some`,
`tokLegacyFailureVoice=none` and the same bound payload/source/datagram relations with S2. Episode 2:
`cellPendArmed=0`, `cellWaiterArmed=1`, `cellTokenSetAfter=false`, `cellOutcome=error`,
`cellErrorKind=cancelled`, `cellCount=1`, `cellPendAfter=0`, `cellWaiterAfter=0`, `cellCountFinal=1`; the legacy
receive reports `cellLegacyRecv=some`, `cellLegacyFailureVoice=none` and the bound S3 payload/source/datagram
relations. Distinct S1/S2 payloads bind no loss and no duplicate without asserting UDP ordering between queued
sends.

**Why:** stopping a wait must never consume a datagram, must clean up its timer and stop observer eagerly, and
must leave the handle usable for the next controlled or legacy receive.

**Fields bound:** `failureVoice`, `tokPendArmed`, `tokWaiterArmed`, `tokTokenSetAfter`, `tokOutcome`,
`tokErrorKind`, `tokCount`, `tokPendAfter`, `tokWaiterAfter`, `tokAdvanceAfterStop`, `tokCountFinal`,
`tokNextPendWhileArmed`, `tokNextSentPayloadHex`, `tokNextSentPayloadLen`, `tokNextOutcome`,
`tokNextErrorKind`, `tokNextPayloadHex`, `tokNextPayloadLen`, `tokNextSrcHost`, `tokNextSrcPort`,
`tokNextSenderHost`, `tokNextSenderPort`, `tokNextDatagramSize`, `tokNextTruncated`, `tokLegacyRecv`,
`tokLegacyFailureVoice`, `tokLegacySentPayloadHex`, `tokLegacySentPayloadLen`, `tokLegacyPayloadHex`,
`tokLegacyPayloadLen`, `tokLegacySrcHost`, `tokLegacySrcPort`, `tokLegacySenderHost`, `tokLegacySenderPort`,
`tokLegacyDatagramSize`, `tokLegacyTruncated`, `cellPendArmed`, `cellWaiterArmed`, `cellTokenSetAfter`,
`cellOutcome`, `cellErrorKind`, `cellCount`, `cellPendAfter`, `cellWaiterAfter`, `cellCountFinal`,
`cellLegacyRecv`, `cellLegacyFailureVoice`, `cellLegacySentPayloadHex`, `cellLegacySentPayloadLen`,
`cellLegacyPayloadHex`, `cellLegacyPayloadLen`, `cellLegacySrcHost`, `cellLegacySrcPort`, `cellLegacySenderHost`,
`cellLegacySenderPort`, `cellLegacyDatagramSize`, `cellLegacyTruncated`.

**Same-run detector controls:** `net_error_outcome cancelled`, `net_ok_outcome`, `settlement_count_ok`,
`pending_armed_ok`, `pending_zero_ok`, `waiter_armed_ok`, `waiter_cleared_ok`, `field_is_true`,
`field_is_false`, `field_is_none`, `hex_len_ok`, `hex_equal_ok` and `is_decimal` with positive and negative
controls in the same run; a failed detector control is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared controlled-receive base observation above.

**Mock shape:** shared loopback and `HarnessClock` mock above: fresh `127.0.0.1` clients, explicit virtual
clock, stop handles constructed from public `Task.Join`/`Task.Cancel`, fired through public `Task.Task.cancel`
or `Task.Join.resolveFirst`, observer counts read through public `Join.waiterCount`; no live clock, external
network or private hook. Datagrams are sent after stop only; distinct payloads separate no-loss from duplicate
delivery.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD8`.

## UD9 — close wakes a parked controlled receive as `.closed`, leaves no waiter/timer, and preserves legacy close

**Actor:** a public Lean caller in the temporary native driver driving `Client.recvFromWith?`, `Client.recvFrom`
and `Client.close` on loopback clients under `HarnessClock`.

**Boundary:** the `record:udp|case=UD9|...` line; close-settled `.error .closed`, cleanup, closed-handle
refusals and unchanged legacy close settlement are the subject.

**Given:** one fresh `HarnessClock` per invocation and fresh loopback handles per episode; each parked receive is
armed before close; stop handles are public `Task.Task.mk cell token` values.

**When:** (1) the driver arms a controlled receive with `maxSize=64`, `deadline=some 1000ms`,
`stop=some stop1`, records pending and waiter count while parked, calls public `receiver.close` while parked,
awaits the controlled result, records pending, waiter count and an advance, then fires stop1 and advances the
clock once more after the result; on the closed handle it calls `Client.recvFromWith?` with `maxSize=64`,
`deadline=some 1000ms` and a fresh `stop2`, then legacy `receiver.recvFrom 64` catching its `IO.Error`. (2) On a
fresh loopback pair it arms legacy `Client.recvFrom 64`, calls `receiver.close` while it is parked, and awaits
the legacy result.

**Then:** `failureVoice=none`. Episode 1: `parkedPendArmed=1`, `parkedWaiterArmed=1`, `closeResult=ok`,
`closeVoice=none`, `parkedOutcome=error`, `parkedErrorKind=closed`, `parkedCount=1`, `parkedPendAfter=0`,
`parkedWaiterAfter=0`, `parkedAdvanceAfter=false`, `parkedCountAfterLate=1`, `parkedPendAfterLate=0`,
`parkedWaiterAfterLate=0`; the closed-handle controlled call reports `closedControlledOutcome=error`,
`closedControlledErrorKind=closed`, `closedControlledCount=1`, `closedControlledPendAfter=0`,
`closedControlledWaiterAfter=0` (no timer or observer armed before the closed refusal); the closed-handle legacy
call reports `closedLegacyResult=error` with `closedLegacyVoice` equal to the exact sentence
`Udp.Client: recvFrom: the socket is closed`. Episode 2: `legacyCloseRecv=none`,
`legacyCloseFailureVoice=none`, `legacyCloseCount=1`, `legacyCloseResult=ok`, `legacyCloseVoice=none`; a
failure, `some` or second settlement fails the `Then`.

**Why:** close is terminal: it must wake a parked controlled receive as typed `.closed` with no residual waiter
or timer, refuse later operations with their exact closed voices, and preserve the legacy close-to-`none`
settlement.

**Fields bound:** `failureVoice`, `parkedPendArmed`, `parkedWaiterArmed`, `closeResult`, `closeVoice`,
`parkedOutcome`, `parkedErrorKind`, `parkedCount`, `parkedPendAfter`, `parkedWaiterAfter`, `parkedAdvanceAfter`,
`parkedCountAfterLate`, `parkedPendAfterLate`, `parkedWaiterAfterLate`, `closedControlledOutcome`,
`closedControlledErrorKind`, `closedControlledCount`, `closedControlledPendAfter`, `closedControlledWaiterAfter`,
`closedLegacyResult`, `closedLegacyVoice`, `legacyCloseRecv`, `legacyCloseFailureVoice`, `legacyCloseCount`,
`legacyCloseResult`, `legacyCloseVoice`.

**Same-run detector controls:** `net_error_outcome closed`, `closed_voice_parse recvFrom`, `closed_refusal_ok`,
`live_success_ok`, `field_is_none`, `settlement_count_ok`, `pending_armed_ok`, `pending_zero_ok`,
`waiter_armed_ok`, `waiter_cleared_ok`, `field_is_true` and `field_is_false` with positive and negative
controls in the same run; failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared controlled-receive base observation above.

**Mock shape:** shared loopback and `HarnessClock` mock above: fresh `127.0.0.1` clients, explicit virtual
clock, parked controlled and legacy receives armed before close, public stop fields and `Join.waiterCount`; no
live clock, external network or private state.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD9`.

## UD10 — one admitted receive at a time: controlled and legacy mixed concurrency refuse `.busy`/busy voice

**Actor:** a public Lean caller in the temporary native driver driving both `Client.recvFromWith?` and legacy
`Client.recvFrom` on the same loopback client, with one receive parked and a second receive of the other or same
form attempted.

**Boundary:** the `record:udp|case=UD10|...` line; typed `.error .busy` for the controlled side, the exact
legacy busy error sentence for the legacy side, and preserved first-receive delivery are the subject.

**Given:** one fresh `HarnessClock` per invocation and fresh loopback client handles per episode; one receive is
parked before the concurrent attempt; the observed payload is sent after the refusal.

**When:** (1) the driver arms controlled receive A (`maxSize=64`, `deadline=none`, `stop=none`), leaves it
parked, submits controlled receive B on the same client (`maxSize=64`, `deadline=none`, `stop=none`), then
submits legacy `recvFrom 64` catching its `IO.Error`, then sends payload B1 and awaits A. (2) On a fresh loopback
pair it arms legacy `recvFrom 64`, leaves it parked, submits controlled `recvFromWith?` (`maxSize=64`,
`deadline=none`, `stop=none`), then sends payload B2 and awaits the legacy receive.

**Then:** `failureVoice=none`. Episode 1: `secondControlledOutcome=error`,
`secondControlledErrorKind=busy`, `secondControlledCount=1`, `legacyWhileControlledResult=error` with
`legacyWhileControlledVoice` equal to the exact sentence `Udp.Client: a receive is already in progress`; first
receive A reports `firstOutcome=ok`, `firstErrorKind=none`, `firstCount=1`, bound `firstPayloadHex`/`Len` equal
to `firstSentPayloadHex`/`Len`, source equal to the sender's bound endpoint, `firstDatagramSize` equal to
`firstSentPayloadLen`, `firstTruncated=false` (the busy probes neither consumed nor dropped B1). Episode 2:
`controlledWhileLegacyOutcome=error`, `controlledWhileLegacyErrorKind=busy`,
`controlledWhileLegacyCount=1`; the legacy receive reports `legacyRecv=some`, `legacyFailureVoice=none`,
`legacyCount=1` and the bound B2 payload/source/datagram relations with `legacyTruncated=false`.

**Why:** shared admission across both receive forms must refuse a second concurrent receive without touching the
first receive's datagram or admission.

**Fields bound:** `failureVoice`, `secondControlledOutcome`, `secondControlledErrorKind`, `secondControlledCount`,
`legacyWhileControlledResult`, `legacyWhileControlledVoice`, `firstOutcome`, `firstErrorKind`, `firstCount`,
`firstSentPayloadHex`, `firstSentPayloadLen`, `firstPayloadHex`, `firstPayloadLen`, `firstSrcHost`, `firstSrcPort`,
`firstSenderHost`, `firstSenderPort`, `firstDatagramSize`, `firstTruncated`,
`controlledWhileLegacyOutcome`, `controlledWhileLegacyErrorKind`, `controlledWhileLegacyCount`, `legacyRecv`,
`legacyFailureVoice`, `legacyCount`, `legacySentPayloadHex`, `legacySentPayloadLen`, `legacyPayloadHex`,
`legacyPayloadLen`, `legacySrcHost`, `legacySrcPort`, `legacySenderHost`, `legacySenderPort`,
`legacyDatagramSize`, `legacyTruncated`.

**Same-run detector controls:** `net_error_outcome busy`, `net_ok_outcome`, `settlement_count_ok`,
`busy_voice_ok`, `busy_refusal_ok`, `field_is_none`, `hex_len_ok`, `hex_equal_ok`, `is_decimal` and
`field_is_false` with positive and negative controls in the same run; failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared controlled-receive base observation above.

**Mock shape:** shared loopback and `HarnessClock` mock above: fresh `127.0.0.1` clients, one receive parked
before the concurrent attempt, explicit scripted send after the refusal, no live clock, external network, peer
process or private state.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD10`.

## Pinned controlled datagram client (UD11–UD18)

The pinned controlled receive surface is `LeanIn.Net.Udp.RecvFromControls` and
`LeanIn.Net.Udp.PinnedClient.recvFromWith?`, whose typed outcome is
`Task.EAsync LeanIn.Net.Error RecvFrom`. UD11–UD18 drive it through a separate temporary native driver
compiled from stdin with the same route-probe, object-facet and link idiom as UD4–UD10 (local loopback only,
two-worker carrier executor, `HarnessClock` virtual time except UD18's single bounded live-clock case, no
external peer or network service). The fixture is `tests/udp-contract.sh`:

```bash
nix develop -c bash tests/udp-contract.sh UD11
nix develop -c bash tests/udp-contract.sh UD12
nix develop -c bash tests/udp-contract.sh UD13
nix develop -c bash tests/udp-contract.sh UD14
nix develop -c bash tests/udp-contract.sh UD15
nix develop -c bash tests/udp-contract.sh UD16
nix develop -c bash tests/udp-contract.sh UD17
nix develop -c bash tests/udp-contract.sh UD18
```

Scenario ids come from the temporary pinned-controlled driver's
`<UD11|UD12|UD13|UD14|UD15|UD16|UD17|UD18>` selector. `UD11`–`UD18` cover the controlled `PinnedClient`
receive, owner-lane delivery and refusal, owner-lane composition while parked, and the single bounded
live-clock case. Exit statuses follow the table above: `0` pass; `1` the scenario's own `Then` failed; `2`
setup (no/unknown scenario id, build or probe failure other than absent route, absent/repeated/malformed
record, or a same-run detector control that failed to fire); `3` the intended pinned-controlled public route is
absent at this revision (the pinned-controlled route probe reports the absent module or route names, with no
record produced); `124` watchdog expiry; `137` SIGKILL.

### Shared base observation (Reachability: new surface, UD11–UD18)

The nominated base is `f20f288c34d7df6b8805f9b8815e89ee07f7d618`. At that base `LeanIn/Net/Udp.lean` exists
with the legacy `Client`/`PinnedClient` route and lacks the controlled receive routes;
`PinnedClient.recvFrom` takes only `maxSize : Nat`, `RecvFrom` has only the four legacy fields, and there is
no `RecvFromControls` or `PinnedClient.recvFromWith?`. UD11–UD18 deliberately use only the public
`PinnedClient` surface, `RecvFromControls`, and existing runtime primitives — never `Client.recvFromWith?` or
the UD6–UD10 driver material — so the pinned boundary's absence is observed cleanly at `f20f288` without
depending on the shared controlled API.

- **Absence evidence.** The additive pinned-controlled route probe names `LeanIn.Net.Udp.RecvFromControls`
  and `LeanIn.Net.Udp.PinnedClient.recvFromWith?` with the declared signature
  `(pc : PinnedClient) (clock : Runtime.Clock) (controls : RecvFromControls) : Task.EAsync LeanIn.Net.Error RecvFrom`
  (the return type is bound explicitly). At `f20f288` the probe fails elaboration with unknown identifier or
  constant diagnostics naming `RecvFromControls` and `PinnedClient.recvFromWith?`, prints that the pinned
  controlled public route is absent, and exits `3` before any record or driver is produced. No
  `record:udp|case=UDn|` line exists at base; this is neither a red nor a pass.
- **Detector-validity control.** In the same base invocation the companion legacy pinned probe names the
  present `LeanIn.Net.Udp.PinnedClient` and its legacy operations (`open`, `sendTo`, `recvFrom`, `close`,
  `localAddr`, `RecvFrom` fields) and compiles green with the exact same
  `lake env lean --load-dynlib=... --stdin -c` invocation and object-facet prerequisites as the
  pinned-controlled probe. The absence reading therefore comes from the absent names, not a broken compiler,
  module, or probe.
- **Equivalent-exposure check.** At base
  `git grep -inE "recvFromWith|RecvFromControls|recvWith|deadline" f20f288... -- LeanIn/Net/Udp.lean` has
  zero matches. The base `stop` hits are owner-stop/close-waiter semantics rather than a receive deadline or
  stop control. There is no equivalent pinned controlled receive under another name.
- **Base run procedure and classification.** The base tree is extracted with `git archive f20f288...` into a
  throwaway tree, only the new `tests/udp-contract.md` and `tests/udp-contract.sh` bytes are overlaid, the
  normal UD4/UD5 build prerequisites are prepared (`tcpClient` response file, interpreter dynlib,
  `LeanIn.Net.Udp` object facet), and each of `UD11`–`UD18` exits `3` at the pinned-controlled route probe
  with absence diagnostics and no `record:udp` line; the companion legacy pinned probe compiles green in the
  same invocation and the equivalent-exposure grep is zero. No reconstructed cut, no waiver, no watchdog
  timeout, and no vacuous pass is used. Each of UD11–UD18 has `Reachability: new surface` at that base and no
  pre-fix record to assert; the identical contract bytes run green on the final worktree with UD1–UD10 and
  `PARSER` unchanged and green.

### Shared contract shape, driver mock shape, and detectors (UD11–UD18)

**Actor and boundary.** A public Lean caller in the temporary native driver process, using only
`LeanIn.Net.Udp.PinnedClient`, `LeanIn.Net.Udp.RecvFromControls`, `LeanIn.Net.Udp.RecvFrom`,
`LeanIn.Net.Error`, `LeanIn.Runtime.HarnessClock`/`Clock`/`Clock.live`/`Hooks`, public
`Task.Task`/`Task.Cancel`/`Task.Join`/`Task.Async`/`Task.EAsync`/`Task.Item`, `Runtime.fired`,
`Sched.Executor.tryPushPinnedRaw`, `Runtime.sharedPush`, `Runtime.startCarriers`,
`Runtime.Spawn.spawnCallerLane`, `Runtime.Leaf.awaitPromiseE`, and public `IO.getTID`. The boundary is the
driver's single `record:udp|case=<UDn>|...` stdout line and exit status, read by `parse_record`; every
assertion binds its own named fields. No private field, internal counter, hook, or source text is read.

**Driver and fixture shape.** UD11–UD18 add a new temporary-driver heredoc compiled from stdin against the
built tree and linked through the existing `tcpClient` link response file with the `LeanIn.Net.Udp` object
appended; no tracked executable and no Lake target is added. The fixture first runs the companion legacy
pinned probe and then the pinned-controlled route probe; absence exits `3` before any driver or record is
produced. A driver exception records `failureVoice=<detail>`; the record otherwise carries
`failureVoice=none`. `124` and `137` are reported apart as watchdog expiry and SIGKILL, `2` is setup, and an
absent pinned-controlled route exits `3`.

**Shared mock shape.** No external system, network service, external peer process, language model, or live
clock is reached except UD18's single bounded live-clock case. Each scenario runs in the temporary native
driver on a fresh two-worker `LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2` with carriers started on
workers `0` and `1` (`Runtime.startCarriers e 2`), the driver root spawned on worker `0`'s pinned lane via
`Runtime.Spawn.spawnCallerLane e`, and worker `1` reached through the public pinned-lane/`runOnLaneTo` helper
built from `Task.Item.ofIndexed`/`Runtime.fired`/`Sched.Executor.tryPushPinnedRaw`. Every episode opens fresh
`PinnedClient` handles bound on `127.0.0.1` ephemeral loopback ports in the same process; no other peer
exists. UD11–UD17 use one fresh `Runtime.HarnessClock.new` per invocation and `HarnessClock.clock hc`
virtual time; `HarnessClock.advance` is the only clock motion for expiry and pending readings use
`HarnessClock.pending`. UD18 is the only live-clock scenario (`Runtime.Clock.live` with `Runtime.Hooks.new`),
and its outer timeout watchdog bounds the invocation only and is never a `Then`. No scenario asserts elapsed
time, wall time, or `IO.monoNanosNow`; no assertion reads a live clock.

**Determinism and arming.** Parked controlled receives are armed by spawning the public
`PinnedClient.recvFromWith?` call, resolving a public spawned-start promise before the driver's scripted
action, and awaiting the spawned task through public `Task.Async.await`; a direct `Task.EAsync` do-bind call
may instead be made after a send to the already-bound receiver socket, so the loopback datagram is queued by
the kernel and the call observes it without a race. Distinct payloads per send bind "no loss/no duplicate"
without UDP ordering assumptions. Each call has a per-call settlement counter incremented once after its
result resolves. Stop handles are public `Task.Task.mk cell token` pairs from fresh public `Task.Join`/
`Task.Cancel`; stop firing uses public `Task.Task.cancel` or `Task.Join.resolveFirst` from worker `1` where
stated. Caller timers in UD12 are armed on the same supplied `HarnessClock.clock hc` from the owner lane; the
fire action records `IO.getTID` and enqueues an owner-lane command (public pinned push), and the command
performs the public `sendTo` and resolves a done cell.

**Thread, worker, and outcome relations.** Every scenario records `ownerWorker` (from the owner-lane step's
`ctx.currentOwnerLane?`, asserted `0`), `foreignLane` (asserted `1`), `ownerTid` (public `IO.getTID` read on
the owner lane), and `foreignTid` (public `IO.getTID` read in a worker-1 probe); all TID fields pass additive
`tid_ok` (nonzero decimal) and satisfy `ownerTid != foreignTid`. Each outcome, command, or timer observation
records its own `deliverWorker`/`deliverTid` (or `commandWorker`/`commandTid`, `timerFireTid`) and binds
`deliverWorker = ownerWorker = 0`, `deliverTid = ownerTid`, and `deliverTid != foreignTid` where the operation
delivers on the owner lane. Off-owner attempts record `attemptWorker`/`attemptTid` and bind them to the
worker-1 probe and the refusal parser operands. Controlled results render `.ok d` as `outcome=ok`,
`errorKind=none`, and `.error e` as `outcome=error`, `errorKind=<kind>`. Pinned legacy `recvFrom` renders
`.ok (some d)` as `recv=some`, `failureVoice=none`, `errorKind=none`; `.ok none` as `recv=none`,
`failureVoice=none`, `errorKind=none`; `.error e` as `recv=error`, `errorKind=<kind>`, and
`failureVoice=<oneLine text>`. Every field is non-empty and free of `|`/newline.

**Same-run detector controls.** Every `UD1n_detector_control` exercises every predicate its check calls with
positive and negative synthetic inputs in the same invocation: existing `net_ok_outcome`,
`net_error_outcome`, `settlement_count_ok`, `pending_armed_ok`, `pending_zero_ok`, `waiter_armed_ok`,
`waiter_cleared_ok`, `hex_len_ok`, `hex_equal_ok`, `prefix_ok`, `field_is_true`, `field_is_false`,
`field_is_none`, `field_absent_ok`, `is_decimal`, `live_success_ok`, `lane_refusal_parse` (existing three
voices), and new `tid_ok` and `recv_with_refusal_parse` where used. A control that fails to fire is setup exit
`2`, never a `Then`.

**Monadic and compiled-machine awaitability.** No compiled `async def` machine await probe is added for
UD11–UD18. The pinned-controlled route probe compiles the public declaration at the exact type
`(pc : PinnedClient) (clock : Runtime.Clock) (controls : RecvFromControls) : Task.EAsync LeanIn.Net.Error RecvFrom`,
so the machine-awaitable signature is compile-pinned; UD11 exercises both a direct `Task.EAsync` do-bind call
and a spawned task awaited through public monadic `Task.Async.await` on the owner lane; the two
`docs/interface.md` awaitability rows are pinned by CIG4 and DM6; and generic compiled machine-op await
lowering is covered by the existing awaitability and direct-machine contracts.

## UD11 — pinned controlled receive returns typed data with slicing and owner-lane delivery

**Actor:** a public Lean caller in the temporary native driver driving `LeanIn.Net.Udp.PinnedClient.recvFromWith?`
on owner worker 0 with `HarnessClock.clock` (no deadline or stop armed) and a second owner-lane `PinnedClient`
sender.

**Boundary:** the `record:udp|case=UD11|...` line; `.ok RecvFrom` data, slicing fields, and owner worker and
thread-id delivery for both direct `Task.EAsync` do-bind and monadic `Task.Async.await` paths.

**Given / When / Then:**

1. **Exact spawned EAsync do-bind data (`maxSize=64`).** Open `receiver` and `sender` on owner worker 0 and
   record `ownerWorker=0`, `ownerTid`, `foreignLane=1`, `foreignTid`. Spawn the controlled receive on the
   owner lane with `controlsNo 64`; the body resolves its started promise, calls
   `PinnedClient.recvFromWith? receiver clock (controlsNo 64)` in a `Task.EAsync` do-bind, and increments its
   settlement count and records the continuation worker and TID. After awaiting the started promise, send
   payload P1 from `sender` to the receiver on the owner lane and await the spawned handle through public
   `Task.Async.await`. The record reports `exactOutcome=ok`, `exactErrorKind=none`, `exactCount=1`,
   `exactDeliverWorker=0`, `exactDeliverTid=ownerTid`, `exactSentPayloadHex`/`Len`,
   `exactPayloadHex`/`Len`, `exactSrcHost`/`Port`, `exactSenderHost`/`Port`, `exactDatagramSize`, and
   `exactTruncated=false`. Assert payload equality with both lengths bound to their own hex fields,
   `exactPayloadLen=exactSentPayloadLen`, source equal to the sender's bound endpoint (`senderHost=127.0.0.1`,
   decimal `senderPort`), `exactDatagramSize=exactPayloadLen`, owner worker `0`, `exactDeliverTid=ownerTid`,
   and `exactDeliverTid != foreignTid`.
2. **Slice and direct `Task.EAsync` do-bind (`maxSize=8`, 40-byte payload).** The sender submits the 40-byte
   P2 to the bound receiver address, then the driver directly calls
   `PinnedClient.recvFromWith? receiver clock (controlsNo 8)` in a `Task.EAsync` do-bind and records
   `sliceMaxSize=8`, `sliceOutcome=ok`, `sliceErrorKind=none`, `sliceCount=1`, `sliceDeliverWorker=0`,
   `sliceDeliverTid=ownerTid`, sent/payload hex and lengths, source and sender endpoints, `sliceDatagramSize`,
   and `sliceTruncated`. Assert `sliceMaxSize=8`, `sliceSentPayloadLen=40 > sliceMaxSize`,
   `slicePayloadLen=sliceMaxSize`, payload a prefix of sent, `sliceDatagramSize=sliceSentPayloadLen=40 >
   sliceMaxSize`, `sliceTruncated=true`, source equal to the sender's bound endpoint, owner worker `0`, and
   owner TID not foreign.

**Why:** typed controlled data on the pinned surface must preserve slicing honesty and deliver the
continuation on the owner lane for both await shapes.

**Fields bound:** `failureVoice`, `ownerWorker`, `ownerTid`, `foreignLane`, `foreignTid`, `exactOutcome`,
`exactErrorKind`, `exactCount`, `exactDeliverWorker`, `exactDeliverTid`, `exactSentPayloadHex`,
`exactSentPayloadLen`, `exactPayloadHex`, `exactPayloadLen`, `exactSrcHost`, `exactSrcPort`,
`exactSenderHost`, `exactSenderPort`, `exactDatagramSize`, `exactTruncated`, `sliceMaxSize`, `sliceOutcome`,
`sliceErrorKind`, `sliceCount`, `sliceDeliverWorker`, `sliceDeliverTid`, `sliceSentPayloadHex`,
`sliceSentPayloadLen`, `slicePayloadHex`, `slicePayloadLen`, `sliceSrcHost`, `sliceSrcPort`,
`sliceSenderHost`, `sliceSenderPort`, `sliceDatagramSize`, `sliceTruncated`.

**Same-run detector controls:** `hex_len_ok`, `hex_equal_ok`, `prefix_ok`, `field_is_false`, `field_is_none`,
`is_decimal`, `tid_ok`, `net_ok_outcome`, and `settlement_count_ok` each with positive and negative synthetic
controls in the same invocation; failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared pinned base observation above.

**Mock shape:** shared two-worker carrier executor, loopback `PinnedClient` pair, and `HarnessClock` mock;
owner lane worker 0 and worker-1 TID probe; spawned started promise and `Task.Async.await` for episode 1,
pre-sent loopback datagram and direct EAsync call for episode 2; no deadline or stop, no live clock, no
external system.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD11`.

## UD12 — owner-lane composition while a pinned controlled receive is parked

**Actor:** a public Lean caller in the temporary native driver driving two owner-lane `PinnedClient` handles
(`H` as parked receiver and sender, `T` as target receiver), the supplied `HarnessClock.clock`, and a caller
timer armed on that same clock from the owner lane.

**Boundary:** the `record:udp|case=UD12|...` line; owner-lane schedulability and delivery while `H`'s
controlled receive is parked, owner-lane `sendTo` on the same handle, supplied-clock timer/command wakeup
origin/worker/TID, and the abandoned wait's later receive.

**Given / When / Then:**

1. **Parked receive and same-handle `sendTo` from the owner lane.** Open `H` and `T` on owner worker 0 and
   record `ownerWorker=0`, `ownerTid`, `foreignLane=1`, `foreignTid`, and `hHost`/`hPort` from `H.localAddr`.
   Arm `H`'s controlled receive `R1` with `maxSize=64`, `deadline=some 1000ms`, `stop=none` (spawned, started
   promise, settlement count and continuation worker/TID), and record `parkedPendArmed=1` while armed. Call
   `H.sendTo directPayload TAddr` on the owner lane; record `directSendOutcome=ok`,
   `directSendErrorKind=none`, `directSendWorker=0`, `directSendTid=ownerTid`, and the sent payload hex and
   length. Then call `T`'s controlled receive with `maxSize=64` and no deadline for the queued direct datagram;
   record `directRecvOutcome=ok`, `directRecvErrorKind=none`, `directRecvCount=1`,
   `directRecvDeliverWorker=0`, `directRecvDeliverTid=ownerTid`, sent/payload hex and lengths, source and sender
   endpoints bound to `hHost`/`hPort`, `directRecvDatagramSize`, and `directRecvTruncated=false`. Assert the
   direct payload equals its sent payload, source equals `H`'s bound endpoint, owner worker and TID, and that
   `R1` is still parked: `parkedCountBeforeDeadline=0`.
2. **Deadline abandons the wait on the owner lane.** Call `HarnessClock.advance hc` once and record
   `deadlineAdvance=true`; await `R1`, recording `deadlineOutcome=error`, `deadlineErrorKind=deadline`,
   `deadlineCount=1`, `deadlineDeliverWorker=0`, `deadlineDeliverTid=ownerTid`, `deadlinePendAfter=0`, and a
   subsequent advance returning `deadlineAdvanceAfter=false`.
3. **Supplied-clock timer and command run on the owner lane and their `sendTo` delivers the next receive.**
   From the owner lane, arm a one-shot timer on the same `HarnessClock.clock hc` with `clock.scheduleCancel`, a
   fresh cancel token, and an offset after the abandonment instant; its fire action records `timerFireTid` via
   `IO.getTID` and pushes an owner-lane command item onto worker 0 using a public pinned push. The command
   records `commandWorker` (must be `0`) and `commandTid`, calls `H.sendTo timerPayload TAddr` on the same `H`
   handle, records `timerSendOutcome=ok` and `timerSendErrorKind=none`, and resolves a public done cell.
   Advance the harness clock once (`timerAdvance=true`), await the done cell through public `Task.Async.await`,
   and record the timer fields. Then call `T`'s controlled receive with no deadline for the timer datagram and
   record `timerRecvOutcome=ok`, `timerRecvErrorKind=none`, `timerRecvCount=1`, `timerRecvDeliverWorker=0`,
   `timerRecvDeliverTid=ownerTid`, sent/payload hex and lengths, source and sender endpoints bound to
   `hHost`/`hPort`, `timerRecvDatagramSize`, and `timerRecvTruncated=false`. Assert `commandWorker=0`,
   `commandTid=ownerTid`, `timerFireTid=ownerTid != foreignTid`, `commandTid != foreignTid`,
   `timerSendOutcome=ok`/`none`, timer payload equal to its sent payload and different from the direct
   payload, source equal to `H`'s bound endpoint, receiver worker/TID owner, and `receiveCountFinal=1` with
   `R1` single-settled.

**Why:** a parked pinned receive must leave the owner lane schedulable, route timer and command wakeups on
that lane, and leave the handle usable for a `sendTo` on the same handle without firing on a foreign lane.

**Fields bound:** `failureVoice`, `ownerWorker`, `ownerTid`, `foreignLane`, `foreignTid`, `hHost`, `hPort`,
`parkedPendArmed`, `directSendOutcome`, `directSendErrorKind`, `directSendWorker`, `directSendTid`,
`directSentPayloadHex`, `directSentPayloadLen`, `directRecvOutcome`, `directRecvErrorKind`, `directRecvCount`,
`directRecvDeliverWorker`, `directRecvDeliverTid`, `directRecvPayloadHex`, `directRecvPayloadLen`,
`directRecvSrcHost`, `directRecvSrcPort`, `directRecvSenderHost`, `directRecvSenderPort`,
`directRecvDatagramSize`, `directRecvTruncated`, `parkedCountBeforeDeadline`, `deadlineAdvance`,
`deadlineOutcome`, `deadlineErrorKind`, `deadlineCount`, `deadlineDeliverWorker`, `deadlineDeliverTid`,
`deadlinePendAfter`, `deadlineAdvanceAfter`, `timerFireTid`, `commandWorker`, `commandTid`, `timerSendOutcome`,
`timerSendErrorKind`, `timerSentPayloadHex`, `timerSentPayloadLen`, `timerAdvance`, `receiveCountFinal`,
`timerRecvOutcome`, `timerRecvErrorKind`, `timerRecvCount`, `timerRecvDeliverWorker`, `timerRecvDeliverTid`,
`timerRecvPayloadHex`, `timerRecvPayloadLen`, `timerRecvSrcHost`, `timerRecvSrcPort`,
`timerRecvSenderHost`, `timerRecvSenderPort`, `timerRecvDatagramSize`, `timerRecvTruncated`.

**Same-run detector controls:** `net_ok_outcome`, `net_error_outcome deadline`, `settlement_count_ok`,
`pending_armed_ok`, `pending_zero_ok`, `field_is_true`, `field_is_false`, `field_is_none`, `hex_len_ok`,
`hex_equal_ok`, `is_decimal`, `tid_ok` with positive and negative synthetic controls in the same invocation;
failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared pinned base observation above.

**Mock shape:** shared two-worker carrier executor, loopback `PinnedClient` handles, and `HarnessClock` mock;
owner lane worker 0 and worker-1 TID probe; parked `R1` spawned with started promise; same-handle `sendTo`
on the owner lane; caller timer armed on the supplied harness clock from the owner lane firing a public
owner-lane command built from `Task.Item`/`Runtime.fired`/`Sched.Executor.tryPushPinnedRaw`; scripted
`HarnessClock.advance`; no live clock, external system, or wall-time assertion.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD12`.

## UD13 — pinned HarnessClock deadline wins, retires on early win, and leaves no timer for none

**Actor:** a public Lean caller driving owner-lane `PinnedClient.recvFromWith?` with `HarnessClock.clock`, a
fresh `HarnessClock`, and an owner-lane sender `PinnedClient`.

**Boundary:** the `record:udp|case=UD13|...` line; deadline `.error .deadline`, pending timer zero, no timer
for `deadline=none`, early data winning and eagerly retiring its timer, and owner-lane delivery of every
continuation.

**Given / When / Then:** three episodes in one invocation on a fresh loopback `PinnedClient` pair and one
fresh `HarnessClock`, recording `ownerWorker=0`, `ownerTid`, `foreignLane=1`, `foreignTid`:

1. **Deadline wins with no datagram pending.** Arm controlled receive with `maxSize=64`, `deadline=some
   1000ms`, `stop=none`; record `expiryPendArmed=1` while parked; advance the harness clock once recording
   `expiryAdvance=true`; await the result. Assert `expiryOutcome=error`, `expiryErrorKind=deadline`,
   `expiryCount=1`, `expiryDeliverWorker=0`, `expiryDeliverTid=ownerTid`, `expiryPendAfter=0`, and a later
   advance returning `expiryAdvanceAfterWin=false`.
2. **No timer for `deadline=none` and post-deadline usability.** Arm the next controlled receive with
   `deadline=none`, `stop=none`; record `afterDeadlinePendWhileArmed=0` beside the armed `1`; send payload D1;
   await and assert `afterDeadlineOutcome=ok`, `afterDeadlineErrorKind=none`, `afterDeadlineCount=1`,
   `afterDeadlineDeliverWorker=0`, `afterDeadlineDeliverTid=ownerTid`, bound sent/payload hex and lengths,
   source equal to the sender's bound endpoint, `afterDeadlineDatagramSize=afterDeadlineSentPayloadLen`,
   `afterDeadlineTruncated=false`, `afterDeadlinePendAfter=0`, and `expiryCountFinal=1`.
3. **Early data win retires the timer eagerly.** Arm controlled receive with `maxSize=64`, `deadline=some
   1000ms`, `stop=none`; record `earlyPendArmed=1`; send D2; await and assert `earlyOutcome=ok`,
   `earlyErrorKind=none`, `earlyCount=1`, `earlyDeliverWorker=0`, `earlyDeliverTid=ownerTid`, bound
   sent/payload hex and lengths, source equal to the sender's bound endpoint,
   `earlyDatagramSize=earlySentPayloadLen`, `earlyTruncated=false`, `earlyPendAfter=0`, and a subsequent
   advance returning `earlyAdvanceAfterWin=false`.

**Why:** on the pinned surface too, a per-call deadline must expire on the supplied virtual clock, arm no
timer when absent, and retire its timer eagerly when data wins so no timer survives to fire later; every
continuation must remain on the owner lane.

**Fields bound:** `failureVoice`, `ownerWorker`, `ownerTid`, `foreignLane`, `foreignTid`, `expiryPendArmed`,
`expiryAdvance`, `expiryOutcome`, `expiryErrorKind`, `expiryCount`, `expiryDeliverWorker`, `expiryDeliverTid`,
`expiryPendAfter`, `expiryAdvanceAfterWin`, `expiryCountFinal`, `afterDeadlinePendWhileArmed`,
`afterDeadlineOutcome`, `afterDeadlineErrorKind`, `afterDeadlineCount`, `afterDeadlineDeliverWorker`,
`afterDeadlineDeliverTid`, `afterDeadlineSentPayloadHex`, `afterDeadlineSentPayloadLen`,
`afterDeadlinePayloadHex`, `afterDeadlinePayloadLen`, `afterDeadlineSrcHost`, `afterDeadlineSrcPort`,
`afterDeadlineSenderHost`, `afterDeadlineSenderPort`, `afterDeadlineDatagramSize`, `afterDeadlineTruncated`,
`afterDeadlinePendAfter`, `earlyPendArmed`, `earlyOutcome`, `earlyErrorKind`, `earlyCount`, `earlyDeliverWorker`,
`earlyDeliverTid`, `earlySentPayloadHex`, `earlySentPayloadLen`, `earlyPayloadHex`, `earlyPayloadLen`,
`earlySrcHost`, `earlySrcPort`, `earlySenderHost`, `earlySenderPort`, `earlyDatagramSize`, `earlyTruncated`,
`earlyPendAfter`, `earlyAdvanceAfterWin`.

**Same-run detector controls:** `net_ok_outcome`, `net_error_outcome deadline`, `settlement_count_ok`,
`pending_armed_ok`, `pending_zero_ok`, `field_is_true`, `field_is_false`, `field_is_none`, `hex_len_ok`,
`hex_equal_ok`, `is_decimal`, `tid_ok` with positive and negative synthetic controls in the same invocation;
failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared pinned base observation above.

**Mock shape:** shared two-worker carrier executor, loopback `PinnedClient` pair, and `HarnessClock` mock;
owner lane worker 0 and worker-1 TID probe; armed receives spawned via started promise; virtual time moved
only through `HarnessClock.advance`; no live clock, external system, or wall-time assertion.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD13`.

## UD14 — pinned stop ends only the wait and its wake runs on the owner lane from a foreign firer

**Actor:** a public Lean caller driving owner-lane `PinnedClient.recvFromWith?` with a caller-owned public
`Task.Task Unit` stop handle, firing token-plus-cell and cell-only stops from worker 1 under `HarnessClock`.

**Boundary:** the `record:udp|case=UD14|...` line; `.error .cancelled` delivered on the owner lane even when
the stop is fired on foreign worker 1, observer and timer cleanup, and preserved next controlled/legacy
datagrams.

**Given / When / Then:** two episodes with fresh handles per episode and one fresh `HarnessClock`, recording
`ownerWorker=0`, `ownerTid`, `foreignLane=1`, `foreignTid`:

1. **Token-plus-cell stop fired from worker 1 with deadline armed.** Build `stop1` from public
   `Task.Join`/`Task.Cancel`; arm controlled receive with `maxSize=64`, `deadline=some 1000ms`, `stop=some
   stop1`; while parked record `tokPendArmed=1` and `tokWaiterArmed=1`. Run a worker-1 step
   (`runOnLaneTo e 1 0`) that records `tokFireWorker=1` and calls public `Task.Task.cancel stop1` with the
   public shared push there; record `tokTokenSetAfter=true`. Await the result: assert `tokOutcome=error`,
   `tokErrorKind=cancelled`, `tokCount=1`, `tokDeliverWorker=0`, `tokDeliverTid=ownerTid`, `tokPendAfter=0`,
   `tokWaiterAfter=0`, and a later advance returning `tokAdvanceAfterStop=false`. Fire stop1 again and
   advance to record inertness: `tokCountFinal=1`. Then arm the next controlled receive (`maxSize=64`,
   `deadline=none`, `stop=none`), record `tokNextPendWhileArmed=0`, send S1 only after the stop result, and
   await: assert `tokNextOutcome=ok`, `tokNextErrorKind=none`, `tokNextCount=1`, `tokNextDeliverWorker=0`,
   `tokNextDeliverTid=ownerTid`, bound sent/payload hex and lengths, source equal to the sender's bound
   endpoint, `tokNextDatagramSize=tokNextSentPayloadLen`, and `tokNextTruncated=false`.
2. **Cell-only stop fired from worker 1 with `deadline=none`.** Build `stop2`; arm controlled receive with
   `maxSize=64`, `deadline=none`, `stop=some stop2`; while parked record `cellPendArmed=0` and
   `cellWaiterArmed=1`. Run a worker-1 step that records `cellFireWorker=1` and resolves `stop2.cell` through
   public `Task.Join.resolveFirst` without setting the token; record `cellTokenSetAfter=false`. Await:
   assert `cellOutcome=error`, `cellErrorKind=cancelled`, `cellCount=1`, `cellDeliverWorker=0`,
   `cellDeliverTid=ownerTid`, `cellPendAfter=0`, `cellWaiterAfter=0`. Send S2 after the stop result and run
   legacy public `PinnedClient.recvFrom receiver 64` (awaited through the public monadic path), recording
   `cellLegacyRecv=some`, `cellLegacyFailureVoice=none`, `cellLegacyErrorKind=none`, `cellLegacyWorker=0`,
   `cellLegacyTid=ownerTid`, bound sent/payload hex and lengths, source equal to the sender's bound endpoint,
   `cellLegacyDatagramSize=cellLegacySentPayloadLen`, and `cellLegacyTruncated=false`; `cellCountFinal=1`.

**Why:** stopping a pinned wait must never consume a datagram, must clean up its timer and stop observer
eagerly, must route the wake to the owner lane even when the stop is fired elsewhere, and must leave the
handle usable for the next controlled or legacy receive.

**Fields bound:** `failureVoice`, `ownerWorker`, `ownerTid`, `foreignLane`, `foreignTid`, `tokPendArmed`,
`tokWaiterArmed`, `tokFireWorker`, `tokTokenSetAfter`, `tokOutcome`, `tokErrorKind`, `tokCount`,
`tokDeliverWorker`, `tokDeliverTid`, `tokPendAfter`, `tokWaiterAfter`, `tokAdvanceAfterStop`, `tokCountFinal`,
`tokNextPendWhileArmed`, `tokNextOutcome`, `tokNextErrorKind`, `tokNextCount`, `tokNextDeliverWorker`,
`tokNextDeliverTid`, `tokNextSentPayloadHex`, `tokNextSentPayloadLen`, `tokNextPayloadHex`,
`tokNextPayloadLen`, `tokNextSrcHost`, `tokNextSrcPort`, `tokNextSenderHost`, `tokNextSenderPort`,
`tokNextDatagramSize`, `tokNextTruncated`, `cellPendArmed`, `cellWaiterArmed`, `cellFireWorker`,
`cellTokenSetAfter`, `cellOutcome`, `cellErrorKind`, `cellCount`, `cellDeliverWorker`, `cellDeliverTid`,
`cellPendAfter`, `cellWaiterAfter`, `cellCountFinal`, `cellLegacyRecv`, `cellLegacyFailureVoice`,
`cellLegacyErrorKind`, `cellLegacyWorker`, `cellLegacyTid`, `cellLegacySentPayloadHex`,
`cellLegacySentPayloadLen`, `cellLegacyPayloadHex`, `cellLegacyPayloadLen`, `cellLegacySrcHost`,
`cellLegacySrcPort`, `cellLegacySenderHost`, `cellLegacySenderPort`, `cellLegacyDatagramSize`,
`cellLegacyTruncated`.

**Same-run detector controls:** `net_error_outcome cancelled`, `net_ok_outcome`, `settlement_count_ok`,
`pending_armed_ok`, `pending_zero_ok`, `waiter_armed_ok`, `waiter_cleared_ok`, `field_is_true`,
`field_is_false`, `field_is_none`, `hex_len_ok`, `hex_equal_ok`, `is_decimal`, `tid_ok` with positive and
negative synthetic controls in the same invocation; failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared pinned base observation above.

**Mock shape:** shared two-worker carrier executor, loopback `PinnedClient` handles, and `HarnessClock` mock;
owner lane worker 0 and worker-1 TID probe; worker-1 step reaches `Task.Task.cancel`/
`Task.Join.resolveFirst`; stop handles from public `Task.Task.mk`; pending/waiter readings public; distinct
payloads after stop; no live clock, external system, or wall-time assertion.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD14`.

## UD15 — close wakes a parked pinned controlled receive as closed and leaves no waiter, timer, or observer

**Actor:** a public Lean caller driving owner-lane `PinnedClient.recvFromWith?`, `PinnedClient.recvFrom`,
and `PinnedClient.close` under `HarnessClock`.

**Boundary:** the `record:udp|case=UD15|...` line; close-settled `.error .closed` delivered on the owner
lane, waiter/timer/stop-observer cleanup, closed-handle controlled/legacy refusals, and unchanged legacy
close-to-`none`.

**Given / When / Then:** two episodes with fresh handles per episode and one fresh `HarnessClock`, recording
`ownerWorker=0`, `ownerTid`, `foreignLane=1`, `foreignTid`:

1. **Parked controlled receive closed.** Build `stop1`; arm controlled receive with `maxSize=64`,
   `deadline=some 1000ms`, `stop=some stop1`; while parked record `parkedPendArmed=1` and
   `parkedWaiterArmed=1`. Call `receiver.close` on the owner lane; record `closeResult=ok` and
   `closeErrorKind=none`. Await the parked result: assert `parkedOutcome=error`, `parkedErrorKind=closed`,
   `parkedCount=1`, `parkedDeliverWorker=0`, `parkedDeliverTid=ownerTid`, `parkedPendAfter=0`,
   `parkedWaiterAfter=0`, a later advance returning `parkedAdvanceAfter=false`, and inertness after a late
   stop1 fire and advance: `parkedCountAfterLate=1`, `parkedPendAfterLate=0`, `parkedWaiterAfterLate=0`. On
   the closed handle call controlled `recvFromWith?` with `maxSize=64`, `deadline=some 1000ms`, and a fresh
   `stop2`; record `closedControlledOutcome=error`, `closedControlledErrorKind=closed`,
   `closedControlledCount=1`, `closedControlledDeliverWorker=0`, `closedControlledDeliverTid=ownerTid`,
   `closedControlledPendAfter=0`, `closedControlledWaiterAfter=0`. Call legacy
   `PinnedClient.recvFrom receiver 64` on the closed handle; record `closedLegacyOutcome=error`,
   `closedLegacyErrorKind=closed`, `closedLegacyDeliverWorker=0`, `closedLegacyDeliverTid=ownerTid` (typed
   closed, never `none`).
2. **Legacy pinned close settlement unchanged.** On a fresh loopback `PinnedClient` pair, arm legacy
   `PinnedClient.recvFrom receiver 64` (spawned with started promise and count), call `receiver.close` while
   it is parked, and await the legacy result: assert `legacyCloseRecv=none`, `legacyCloseFailureVoice=none`,
   `legacyCloseErrorKind=none`, `legacyCloseCount=1`, `legacyCloseResult=ok`,
   `legacyCloseCallErrorKind=none`, `legacyCloseDeliverWorker=0`, `legacyCloseDeliverTid=ownerTid`.

**Why:** pinned close is terminal and owner-lane routed: it must wake a parked controlled receive as typed
closed with no residual waiter, timer, or stop observer, refuse later operations with typed closed outcomes,
and preserve the legacy close-to-`none` settlement.

**Fields bound:** `failureVoice`, `ownerWorker`, `ownerTid`, `foreignLane`, `foreignTid`, `parkedPendArmed`,
`parkedWaiterArmed`, `closeResult`, `closeErrorKind`, `parkedOutcome`, `parkedErrorKind`, `parkedCount`,
`parkedDeliverWorker`, `parkedDeliverTid`, `parkedPendAfter`, `parkedWaiterAfter`, `parkedAdvanceAfter`,
`parkedCountAfterLate`, `parkedPendAfterLate`, `parkedWaiterAfterLate`, `closedControlledOutcome`,
`closedControlledErrorKind`, `closedControlledCount`, `closedControlledDeliverWorker`,
`closedControlledDeliverTid`, `closedControlledPendAfter`, `closedControlledWaiterAfter`,
`closedLegacyOutcome`, `closedLegacyErrorKind`, `closedLegacyDeliverWorker`, `closedLegacyDeliverTid`,
`legacyCloseRecv`, `legacyCloseFailureVoice`, `legacyCloseErrorKind`, `legacyCloseCount`, `legacyCloseResult`,
`legacyCloseCallErrorKind`, `legacyCloseDeliverWorker`, `legacyCloseDeliverTid`.

**Same-run detector controls:** `net_error_outcome closed`, `net_ok_outcome`, `settlement_count_ok`,
`pending_armed_ok`, `pending_zero_ok`, `waiter_armed_ok`, `waiter_cleared_ok`, `field_is_true`,
`field_is_false`, `field_is_none`, `is_decimal`, `tid_ok`, and `live_success_ok` where applicable with
positive and negative synthetic controls in the same invocation; failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared pinned base observation above.

**Mock shape:** shared two-worker carrier executor, loopback `PinnedClient` pair, and `HarnessClock` mock;
owner lane worker 0 and worker-1 TID probe; closed-handle probes use public operations; stop handles from
public `Task.Task.mk`; no live clock, external system, or wall-time assertion.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD15`.

## UD16 — one pinned receive admitted at a time; a second concurrent receive refuses busy

**Actor:** a public Lean caller driving owner-lane `PinnedClient.recvFromWith?` and legacy
`PinnedClient.recvFrom` on the same loopback handle with one receive parked.

**Boundary:** the `record:udp|case=UD16|...` line; typed `.error .busy` for the second controlled call and
`.error .busy` for the second legacy call, preserved first-receive data, and owner-lane delivery.

**Given / When / Then:** two episodes with fresh pairs and one fresh `HarnessClock`, recording
`ownerWorker=0`, `ownerTid`, `foreignLane=1`, `foreignTid`:

1. **Controlled parked; second controlled and legacy refused.** Arm controlled receive A (`maxSize=64`,
   `deadline=none`, `stop=none`) on the receiver and leave it parked; record its count `0` before the probes
   as `firstCountBeforeProbe=0`. Submit a second controlled receive directly on the same owner lane; record
   `secondControlledOutcome=error`, `secondControlledErrorKind=busy`, `secondControlledCount=1`,
   `secondControlledDeliverWorker=0`, `secondControlledDeliverTid=ownerTid`. Submit legacy
   `PinnedClient.recvFrom receiver 64` directly and capture its typed error: `legacyWhileControlledOutcome=error`,
   `legacyWhileControlledErrorKind=busy`, `legacyWhileControlledCount=1`,
   `legacyWhileControlledDeliverWorker=0`, `legacyWhileControlledDeliverTid=ownerTid`. Send payload B1 from
   the sender and await A: assert `firstOutcome=ok`, `firstErrorKind=none`, `firstCount=1`,
   `firstDeliverWorker=0`, `firstDeliverTid=ownerTid`, bound sent/payload hex and lengths, source equal to the
   sender's bound endpoint, `firstDatagramSize=firstSentPayloadLen`, and `firstTruncated=false`.
2. **Legacy parked; controlled refused.** On a fresh loopback pair arm legacy `PinnedClient.recvFrom receiver
   64` (spawned with started promise and count) and submit controlled `PinnedClient.recvFromWith?` with
   `maxSize=64`, `deadline=none`, `stop=none` directly: record `controlledWhileLegacyOutcome=error`,
   `controlledWhileLegacyErrorKind=busy`, `controlledWhileLegacyCount=1`,
   `controlledWhileLegacyDeliverWorker=0`, `controlledWhileLegacyDeliverTid=ownerTid`. Send B2 and await the
   legacy receive: assert `legacyRecv=some`, `legacyFailureVoice=none`, `legacyErrorKind=none`,
   `legacyCount=1`, `legacyDeliverWorker=0`, `legacyDeliverTid=ownerTid`, bound sent/payload hex and lengths,
   source equal to the sender's bound endpoint, `legacyDatagramSize=legacySentPayloadLen`, and
   `legacyTruncated=false`.

**Why:** shared admission across the pinned legacy and controlled receive forms must refuse a second
concurrent receive without touching the first receive's datagram or admission.

**Fields bound:** `failureVoice`, `ownerWorker`, `ownerTid`, `foreignLane`, `foreignTid`,
`firstCountBeforeProbe`, `secondControlledOutcome`, `secondControlledErrorKind`, `secondControlledCount`,
`secondControlledDeliverWorker`, `secondControlledDeliverTid`, `legacyWhileControlledOutcome`,
`legacyWhileControlledErrorKind`, `legacyWhileControlledCount`, `legacyWhileControlledDeliverWorker`,
`legacyWhileControlledDeliverTid`, `firstOutcome`, `firstErrorKind`, `firstCount`, `firstDeliverWorker`,
`firstDeliverTid`, `firstSentPayloadHex`, `firstSentPayloadLen`, `firstPayloadHex`, `firstPayloadLen`,
`firstSrcHost`, `firstSrcPort`, `firstSenderHost`, `firstSenderPort`, `firstDatagramSize`, `firstTruncated`,
`controlledWhileLegacyOutcome`, `controlledWhileLegacyErrorKind`, `controlledWhileLegacyCount`,
`controlledWhileLegacyDeliverWorker`, `controlledWhileLegacyDeliverTid`, `legacyRecv`, `legacyFailureVoice`,
`legacyErrorKind`, `legacyCount`, `legacyDeliverWorker`, `legacyDeliverTid`, `legacySentPayloadHex`,
`legacySentPayloadLen`, `legacyPayloadHex`, `legacyPayloadLen`, `legacySrcHost`, `legacySrcPort`,
`legacySenderHost`, `legacySenderPort`, `legacyDatagramSize`, `legacyTruncated`.

**Same-run detector controls:** `net_error_outcome busy`, `net_ok_outcome`, `settlement_count_ok`,
`field_is_none`, `hex_len_ok`, `hex_equal_ok`, `is_decimal`, `tid_ok`, `field_is_false` with positive and
negative synthetic controls in the same invocation; failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared pinned base observation above.

**Mock shape:** shared two-worker carrier executor, loopback `PinnedClient` pair, and `HarnessClock` mock;
owner lane worker 0 and worker-1 TID probe; one receive parked before each concurrent attempt; distinct
B1/B2 payloads; no live clock, external system, or wall-time assertion.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD16`.

## UD17 — off-owner pinned controlled receive refuses exactly before admission, state, or socket work

**Actor:** a public Lean caller in the temporary native driver firing owner-lane `PinnedClient` operations and
off-owner attempts on worker 1 of the same executor.

**Boundary:** the `record:udp|case=UD17|...` line; exact `Udp.PinnedClient.recvFromWith?` owner-refusal
sentence before admission, lifecycle, or native work; unchanged `sendTo`/`recvFrom`/`close` owner-refusal
voices; no delivery or state change from refused attempts.

**Given / When / Then:** one invocation with a fresh receiver/sender pair opened on owner worker 0, recording
`ownerWorker=0`, `ownerTid`, `foreignLane=1`, `foreignTid`:

1. Arm an owner-lane controlled receive on the receiver (`maxSize=64`, `deadline=none`, `stop=none`), wait for
   its started promise, and record `ownerParkedCountBefore=0`.
2. Run the off-owner body on worker 1 (`runOnLaneTo e 1 0`) recording `attemptWorker=1` and `attemptTid`, and
   performing four public operations on the receiver and sender handles, capturing typed results:
   - `PinnedClient.recvFromWith? receiver clock (controlsNo 64)` -> `withRefusalOutcome=error`,
     `withRefusalErrorKind=io`, and `withRefusalVoice` equal to the exact sentence
     `Udp.PinnedClient.recvFromWith?: the step is firing on worker 1, not the client's owner worker 0 (or it is on another executor); run the operation on the client's owner lane`
     (not `.busy` despite the parked owner receive, proving the owner gate precedes admission);
   - legacy `PinnedClient.recvFrom receiver 64` -> `recvRefusalOutcome=error`, `recvRefusalErrorKind=io`,
     and `recvRefusalVoice` equal to the exact `Udp.PinnedClient.recvFrom` owner-refusal sentence;
   - `PinnedClient.sendTo sender attemptPayload receiverAddr` -> `sendRefusalOutcome=error`,
     `sendRefusalErrorKind=io`, and `sendRefusalVoice` equal to the exact `Udp.PinnedClient.sendTo`
     owner-refusal sentence;
   - `PinnedClient.close receiver` -> `closeRefusalOutcome=error`, `closeRefusalErrorKind=io`, and
     `closeRefusalVoice` equal to the exact `Udp.PinnedClient.close` owner-refusal sentence.
   The refusal parser binds the attempt and owner worker operands to `attemptWorker` and `ownerWorker`. After
   return to owner 0, record `ownerParkedCountAfter=0` (the parked receive is undisturbed and no refused
   attempt settled it).
3. On the owner lane send `controlPayload` from the sender to the receiver and await the parked receive:
   assert `controlOutcome=ok`, `controlErrorKind=none`, `controlCount=1`, `controlDeliverWorker=0`,
   `controlDeliverTid=ownerTid`, `controlSentPayloadHex`/`Len`, `controlPayloadHex`/`Len`,
   `controlSrcHost`/`Port`, `controlSenderHost`/`Port`, `controlDatagramSize`, and `controlTruncated=false`;
   the received payload equals `controlPayload` and differs from `attemptPayloadHex`, with the source equal to
   the sender's bound endpoint.
4. Close the receiver from the owner lane and record `ownerCloseOutcome=ok` and `ownerCloseErrorKind=none`.
   Run a second worker-1 attempt on the now-closed receiver with
   `PinnedClient.recvFromWith? receiver clock (controlsNo 64)`, recording `closedWithAttemptWorker=1`,
   `closedWithRefusalOutcome=error`, `closedWithRefusalErrorKind=io`, and `closedWithRefusalVoice`; assert the
   exact `Udp.PinnedClient.recvFromWith?` owner-refusal sentence (not `.closed`, proving the owner gate
   precedes closed-lifecycle work).

**Why:** the pinned surface's safety promise — a foreign lane must never observe or alter another lane's
datagram state, even on a closed or busy handle.

**Fields bound:** `failureVoice`, `ownerWorker`, `ownerTid`, `foreignLane`, `foreignTid`, `attemptWorker`,
`attemptTid`, `ownerParkedCountBefore`, `ownerParkedCountAfter`, `withRefusalOutcome`, `withRefusalErrorKind`,
`withRefusalVoice`, `recvRefusalOutcome`, `recvRefusalErrorKind`, `recvRefusalVoice`, `sendRefusalOutcome`,
`sendRefusalErrorKind`, `sendRefusalVoice`, `closeRefusalOutcome`, `closeRefusalErrorKind`,
`closeRefusalVoice`, `attemptPayloadHex`, `attemptPayloadLen`, `controlOutcome`, `controlErrorKind`,
`controlCount`, `controlSentPayloadHex`, `controlSentPayloadLen`, `controlPayloadHex`, `controlPayloadLen`,
`controlSrcHost`, `controlSrcPort`, `controlSenderHost`, `controlSenderPort`, `controlDatagramSize`,
`controlTruncated`, `controlDeliverWorker`, `controlDeliverTid`, `ownerCloseOutcome`, `ownerCloseErrorKind`,
`closedWithAttemptWorker`, `closedWithRefusalOutcome`, `closedWithRefusalErrorKind`, `closedWithRefusalVoice`.

**Same-run detector controls:** additive `recv_with_refusal_parse` accepts the exact
`Udp.PinnedClient.recvFromWith?` sentence with bound attempt/owner operands and rejects another operation's
voice, a missing owner index, a missing attempt index, swapped operands, and a near-miss trailing period;
existing `lane_refusal_parse` accepts each exact `sendTo`/`recvFrom`/`close` sentence and rejects defects;
`net_error_outcome busy`/`closed`/`io`, `net_ok_outcome`, `settlement_count_ok`, `live_success_ok`,
`hex_len_ok`, `hex_equal_ok`, `field_is_false`, `field_is_none`, `is_decimal`, and `tid_ok` carry
positive/negative synthetic controls in the same invocation; failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared pinned base observation above.

**Mock shape:** shared two-worker carrier executor, loopback `PinnedClient` pair, and `HarnessClock` mock;
owner lane worker 0, off-owner attempts on worker 1 reached through public pinned-lane push; exact sentences
parsed with `lane_refusal_parse`/`recv_with_refusal_parse` binding attempt and owner worker values to record
fields; no live clock, external system, or private state.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD17`.

## UD18 — the single bounded live-clock deadline case keeps the pinned socket usable

**Actor:** a public Lean caller driving owner-lane `PinnedClient.recvFromWith?` with the real
`Runtime.Clock.live (Runtime.Hooks.new)` on a two-worker carrier executor.

**Boundary:** the `record:udp|case=UD18|...` line; real live-clock deadline expiry with no datagram pending
returns `.error .deadline` on the owner lane, and the same handle remains open and useful for a later
controlled receive.

**Given / When / Then:** one invocation on a fresh loopback `PinnedClient` pair, recording `ownerWorker=0`,
`ownerTid`, `foreignLane=1`, `foreignTid`:

- Open the receiver and sender on owner worker 0; build hooks with public `Runtime.Hooks.new` and the live
  clock with public `Runtime.Clock.live hooks`. Spawn a controlled receive on the owner lane with
  `maxSize=64`, `deadline=some 50ms`, `stop=none` (started promise resolved before return); await the started
  promise and await the spawned task through public `Task.Async.await` without sending any datagram before
  the result. Assert `liveOutcome=error`, `liveErrorKind=deadline`, `liveCount=1`, `liveDeliverWorker=0`, and
  `liveDeliverTid=ownerTid` (and `ownerTid != foreignTid`). No elapsed-time or wall-time assertion is made;
  the outer `timeout` watchdog bounds the invocation only and is never a `Then`.
- After the deadline result, send payload P from the sender to the receiver on the owner lane and call a
  controlled receive with `maxSize=64`, `deadline=none`, `stop=none`; await and assert `postOutcome=ok`,
  `postErrorKind=none`, `postCount=1`, `postDeliverWorker=0`, `postDeliverTid=ownerTid`, bound sent/payload
  hex and lengths, source equal to the sender's bound endpoint, `postDatagramSize=postPayloadLen`, and
  `postTruncated=false`.

**Why:** the production live clock path must expire a pinned deadline with no data pending on the owner lane
and leave the same handle open and usable.

**Fields bound:** `failureVoice`, `ownerWorker`, `ownerTid`, `foreignLane`, `foreignTid`, `liveOutcome`,
`liveErrorKind`, `liveCount`, `liveDeliverWorker`, `liveDeliverTid`, `postOutcome`, `postErrorKind`,
`postCount`, `postDeliverWorker`, `postDeliverTid`, `postSentPayloadHex`, `postSentPayloadLen`,
`postPayloadHex`, `postPayloadLen`, `postSrcHost`, `postSrcPort`, `postSenderHost`, `postSenderPort`,
`postDatagramSize`, `postTruncated`.

**Same-run detector controls:** `net_error_outcome deadline`, `net_ok_outcome`, `settlement_count_ok`,
`hex_len_ok`, `hex_equal_ok`, `field_is_false`, `field_is_none`, `is_decimal`, `tid_ok` with positive and
negative synthetic controls in the same invocation; failure is setup exit `2`.

**Reachability / Base observation:** `new surface` at `f20f288c34d7df6b8805f9b8815e89ee07f7d618`; see the
shared pinned base observation above.

**Mock shape:** shared two-worker carrier executor and loopback `PinnedClient` pair; real `Runtime.Clock.live`
with `Runtime.Hooks.new` and the runtime's carrier-loop timer wheel; no external network, peer, or language
model; no datagram before the deadline; no wall-time assertion; outer timeout watchdog (`124` is reported as
watchdog expiry, never a `Then`). UD18 is the only live-clock scenario in the set; UD11–UD17 and unchanged
UD1–UD10 use `HarnessClock` or no clock.

**Paths and focused command:** doc `tests/udp-contract.md`; fixture `tests/udp-contract.sh`; command
`nix develop -c bash tests/udp-contract.sh UD18`.

## PARSER — record-reader self-test

`nix develop -c bash tests/udp-contract.sh PARSER` runs the record reader without any control. It requires a
well-formed `record:udp|case=UD1|…` line to parse with its required fields and payload length accepted, and
requires each of a field without `=`, a malformed key, a repeated key, a near-miss record prefix, a record
without fields, a missing required field and a payload-length mismatch to be rejected with the `Then` status
`1`. A reader that fails to reject a defective record is setup (exit `2`), never a pass.

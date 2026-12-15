# `leanin` — NATS transport plan

The requirements are [`docs/nats-client-transport-requirements.md`](nats-client-transport-requirements.md), written from the consumer's side. This is the `leanin`-side workplan: the deliverables, the order in which each unblocks the next, the files each owns so the work can proceed beside the others, and the evidence each owes. It is a workplan in the shape of [`docs/tokio-workplan.md`](tokio-workplan.md), not an implementation note.

Consumer: `scidonia/nats-lean`, `Lean 4.35.0`.

## 0. The oracle already exists

`scidonia/nats-lean` ships working `nats://`, `tls://`, `ws://` and `wss://` carriers on `Std.Async`: a shared verified TLS stream (`packages/transport-tls/NatsTransportTls/TLS.lean`, `OpenSSL.c`), a TCP channel with `resolve`/`upgradeTls`/`read?`/`close` (`packages/transport-tcp/NatsTransport/Channel.lean`), a WebSocket channel, and the service runtime. Its contracts are the behavioural oracle for each scenario here:

- nine direct-TLS contracts, `packages/transport-tcp/tests/TLS1–TLS9*.contract.md`;
- four `wss://` contracts, `packages/transport-ws/tests/*.contract.md`;
- the service drain/concurrency/failure contracts, `packages/transport-tcp/tests/*.contract.md`.

Two consequences fix the shape of this plan:

1. **TLS is a port, not new capability.** The OpenSSL memory-BIO bridge (`lean_nats_transport_tls_*`) already exists and takes and returns buffers only; it never calls into Lean and never owns the socket. What is new is the pump over `Task.EAsync` and `Tcp.Client`. Trust, chain and name decisions stay in the bridge; they are not re-derived in Lean.
1. **The consumer's own types are the interface.** `Nats.Transport.TLS.Config` and `Nats.Transport.TLS.Error` are what callers classify on. `leanin` mirrors them; it does not mint a finer taxonomy that the adapter would have to fold back down.

## 1. Deliverables

| id      | issue | deliverable                                                                                                                                                                               | owns                                                                                                                                                    | evidence                                                                                                                                                                                   |
| ------- | ----- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **N1**  | #16   | Alignment: the transport record, the cancelable-read shape, the error types, and the `Tcp.Client` ownership handoff                                                                       | new `LeanIn/Net/Transport.lean`, new `LeanIn/Net/Error.lean`, `LeanIn/Net/Tcp.lean` (the claim), a compile-time witness module, a slot runtime contract | `lake build`; the witness builds with `lake build LeanIn.Test.TransportContract`; the slot runtime contract passes with `tests/transport-slot-contract.sh`; the four §6 decisions recorded |
| **N2a** | #17   | Read-deadline byte loss: a stall sweep that fires while a read is parked must not drop the bytes that arrive after it                                                                     | `LeanIn/Runtime/Io.lean`, new `tests/read-deadline-contract.*`                                                                                          | T7 red on the current tree, green after; the raw-registry control still passes                                                                                                             |
| **N2**  | #17   | TCP: `recv?`, IPv6 packing, DNS, typed connect errors                                                                                                                                     | `LeanIn/Net/Tcp.lean`, `LeanIn/Runtime/Io.lean` (after N2a), `c/netuv.c`, `tests/tcp-client-contract.*`                                                 | T1–T6                                                                                                                                                                                      |
| **N3**  | #20   | Runtime: closeable channel with drain, `WaitGroup`/drain, cancellation that reaches a parked read                                                                                         | `LeanIn/Task/Sync.lean`, new `tests/service-runtime-contract.*`                                                                                         | R1–R3                                                                                                                                                                                      |
| **N4**  | #18   | TLS: the bridge and pump on LeanIn's loop, `start` (the TLS-first `connect` convenience is deferred; both consumer carriers call `start`), trust, deadlines, truncation, `close_notify`   | new `LeanIn/Net/Tls.lean`, new `c/tls.c`, `lakefile.lean`, `flake.nix`, new `tests/tls-client-contract.*`, the generated-CA fixture                     | S1–S12; trust sources narrowed to `caFile`, `SSL_CERT_FILE`, `SSL_CERT_DIR` and the TLS 1.2 minimum, with the compiled default store recorded as uncontracted                              |
| **N5**  | #19   | WebSocket, provided by `sc-http-lean`: generic over the transport, `ws://` and `wss://`, cancelable read, bounded close — an external capability, not a LeanIn implementation deliverable | `sc-http-lean` provides the WebSocket layer; LeanIn owns no WebSocket module, contract, fixture, or example                                             | W1–W8 are the NATS client's acceptance for `ws://`/`wss://`, owned and run outside LeanIn; no LeanIn WebSocket module or contract path                                                     |
| **N6**  | #16   | Acceptance: the four carriers together, docs for trust/cancel/close, and TCP/TLS examples (no WebSocket example)                                                                          | `docs/`, `README.md`, `LeanIn/Net.lean`                                                                                                                 | N2–N4's scenarios on one tree; the NATS client composes N5 with N2's and N4's transport capabilities for `ws://`/`wss://`, and its W1–W8 acceptance runs outside LeanIn                    |
| **N7**  | #21   | Async handler authoring: an external-package surface, awaiting a plain operation, the service shell                                                                                       | `LeanIn/Async.lean`, `LeanIn/Async/*`, a new external-package check                                                                                     | the six acceptance items in #21                                                                                                                                                            |

N5 is an **external capability**: `sc-http-lean` provides the WebSocket layer, and W1–W8 are the NATS client's own acceptance for `ws://` and `wss://`, owned and run outside LeanIn. LeanIn owns no WebSocket module, contract, fixture, or example. N5 depends on no LeanIn workstream; N6 depends on N5 and on the N2/N4 transport capabilities the NATS client composes with it.

N7 is the later layer: it is not an input to any carrier, and only its service shell consumes N3.

## 2. Ordering graph

```mermaid
graph TD
  N1["N1 · alignment<br/>transport record · read? · errors · handoff"]
  N2A["N2a · read-deadline byte loss<br/>sweep must not drop bytes"]
  N2["N2 · TCP<br/>recv? · IPv6 · DNS"]
  N3["N3 · runtime<br/>closeable channel · WaitGroup"]
  N4["N4 · TLS<br/>bridge · pump · trust"]
  N5["N5 · WebSocket (external)<br/>sc-http-lean · ws:// · wss://"]
  N6["N6 · acceptance<br/>four carriers · docs"]
  N7["N7 · async handlers<br/>later layer"]

  N2A -->|"no dropped bytes"| N4
  N1 --> N2
  N1 --> N3
  N1 --> N4
  N1 --> N7
  N2 -->|"host connect (DNS)"| N4
  N3 -->|"channel + WaitGroup"| N7
  N2 --> N6
  N3 --> N6
  N4 --> N6
  N5 --> N6
  N7 --> N6
```

The edges are **artifacts, not whole deliverables**. N2a has no inbound edge at all: the sweep fix needs neither the transport record nor any other N1 decision. N4 needs nothing from N2 for `start` or the pump — G0's slot and the claim are enough — and only its convenience `connect host port` waits on N2's host connect. N5 is external: `sc-http-lean` provides the WebSocket layer, it consumes none of LeanIn's transport workstreams, and it depends on no LeanIn workstream. N6 is where composition happens: the NATS client composes N5 with N2's and N4's transport capabilities for `ws://` and `wss://`, so only N6's four-carrier acceptance depends on N5. N7 starts its authoring surface before N3 exists; only the service shell waits.

## 3. Start gates

A gate is a named artifact, and a PR meets it only when the evidence named beside it passes on the merged tree. This table is the instrument for deciding what can start next.

| gate   | artifact                                                                                                                                  | unblocks                                                                                                              | how a PR shows it                                                                                                   |
| ------ | ----------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------- |
| **G0** | `LeanIn/Net/Transport.lean`, `LeanIn/Net/Error.lean`, the `recv?` signature, the `Tcp.Client` handoff signature, `Tls.Config`/`Tls.Error` | every LeanIn workstream's start                                                                                       | `nix develop -c lake build`; the four §6 decisions recorded in this file; `tests/transport-slot-contract.sh` passes |
| **G1** | the sweep byte-loss fix in `Runtime/Io.lean`                                                                                              | N4's pump integration                                                                                                 | T7 red on the unfixed tree, green after; the raw-registry control still passes                                      |
| **G2** | `Tcp.Client.recv?`, the `Transport Tcp.Client` instance, IPv6 and DNS                                                                     | N4's host `connect`, N6's `nats://`, and the NATS client's `ws://` carrier composed with the external WebSocket layer | T1–T6 in `tests/tcp-client-contract.sh`                                                                             |
| **G3** | `Tls.Stream` + `Tls.readPreface`/`start`                                                                                                  | N6's `tls://`, and the NATS client's `wss://` carrier composed with the external WebSocket layer                      | S1–S12 in the new `tests/tls-client-contract.sh`                                                                    |
| **G4** | the closeable channel and `WaitGroup`                                                                                                     | N7's service shell                                                                                                    | R1–R3 in the new `tests/service-runtime-contract.sh`                                                                |
| **G5** | N2–N4 merged and N5's external WebSocket capability available                                                                             | N6                                                                                                                    | every scenario above on one tree, plus the NATS client's W1–W8 acceptance for `ws://`/`wss://`                      |

**Gate status** (update on merge, naming the PR and the command that passed):

| gate | status | evidence                                                                                                                                                                                 |
| ---- | ------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| G0   | met    | #23 (`ae433de`); `lake build`, `LeanIn.Test.TransportContract`, and `tests/transport-slot-contract.sh` pass on the merged tree                                                           |
| G1   | met    | #22 (`856303a`); `tests/read-deadline-contract.sh T7` passes                                                                                                                             |
| G2   | met    | #24 (`70cafa6`); TC1–TC8 pass on the merged tree                                                                                                                                         |
| G3   | met    | #26 (`e4f42a0`); C1a–C1e and S1–S12 pass on the merged tree                                                                                                                              |
| G4   | met    | #25 (`0457aa1`); R1–R3 pass on the merged tree                                                                                                                                           |
| G5   | met    | #24–#27 merged; LeanIn-side scenarios (T, S, R, C) pass on the merged tree with the fixture-API fix; W1–W8 are external NATS-client acceptance and are not run on the LeanIn merged tree |

## 4. What can start now

**N2a starts immediately**, before G0: it touches `Runtime/Io.lean` and a new `tests/read-deadline-contract.*` only, and depends on none of the interface decisions. After G0, the four remaining workstreams start the same day. Nothing below waits for another workstream's *completion*:

| workstream    | first task with no inbound gate                                                                 | what it waits on later                                                   |
| ------------- | ----------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------ |
| N2a           | the sweep fix and T7                                                                            | nothing                                                                  |
| N2            | `recv?` and T5                                                                                  | nothing                                                                  |
| N3            | closeable channel + R1                                                                          | nothing                                                                  |
| N4            | `c/tls.c` and the trust/verification checks, against the pinned `Config`/`Error`                | N2's handoff and `recv?` for `Tls.start` and the pump                    |
| N5 (external) | the external WebSocket capability (`sc-http-lean`), independent of LeanIn's TCP/TLS workstreams | nothing; N6 composes it with N2's and N4's carriers for `ws://`/`wss://` |
| N7            | the external-package authoring surface and the effect extension                                 | N3's channel and `WaitGroup` for the service shell                       |

## 5. Scenarios and their oracle

New scenarios join the existing files where one exists, keeping the IDs already there (`TC1–TC3`); new capabilities get adjacent files in the same idiom.

| `leanin` | file                                                                                                     | oracle                                                                                                                                   |
| -------- | -------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| T1–T6    | `tests/tcp-client-contract.*`                                                                            | requirements §8 TCP; T5 is the stop-path race (no bytes consumed by a cancelled caller read)                                             |
| T7       | new `tests/read-deadline-contract.*`                                                                     | the deadline-path loss: bytes that arrive after a sweep fires stay readable                                                              |
| S1–S12   | new `tests/tls-client-contract.*`                                                                        | `TLS1–TLS9`, plus S10 (TLS 1.2 minimum), S11/S12 (`SSL_CERT_FILE`/`SSL_CERT_DIR`); the compiled default store is uncontracted            |
| W1–W8    | the NATS client's `ws://`/`wss://` acceptance (owned and run outside LeanIn; no file in this repository) | W1–W7 plus W8, typed TLS errors through `wss` (`WSS4`); external NATS-client acceptance, not a LeanIn suite                              |
| R1–R3    | new `tests/service-runtime-contract.*`                                                                   | the consumer's service drain/concurrency/failure contracts                                                                               |
| C1       | new `tests/tcp-claim-contract.*`                                                                         | `Tcp.Client.claim`'s busy, closed, refused-after-claim and idempotent-close branches; owed when N4's `Tls.start` first takes the handoff |

Every scenario keeps the repository's rules: a named actor, an external boundary, a public executable, no external network, and an absence assertion with an affirmative control in the same run. Deadline scenarios follow the existing bounded-wait idiom (`tests/stop-deadline.sh`, `tests/drain-deadline.sh`): a real bound against a deliberately stalled peer, asserting the bound, never a live-clock reading in the assertion.

T7 is the exception, and it is why N2a is its own deliverable. The loss depends on the order of two events — the sweep taking a read's registration, and that read's completion dispatching before the caller resubmits — so a socket-timing test would be deciding the scenario by a race. T7 drives the loop itself in a scripted order, in the idiom of `tests/timeout-cancel-contract.sh`'s `--runtime-time-loser` mode: expire the stall, observe the timeout, deliver the read completion, then read again and assert the bytes are still there, with a same-run affirmative control that reads them normally when no expiry intervenes.

## 6. Decisions recorded at N1

These are §10 of the requirements taken down to one answer each. They are recorded before any dependent work starts; changing one later reopens the workstreams it names.

1. **Cancelable read shape.** Landed as `LeanIn.Net.ReadSlot`, a capacity-one slot plus the existing `race` in `LeanIn/Runtime/Leaf.lean`, not a new `Selector` type. A reader task owns the parked socket read and publishes its completed outcome into the slot; a caller's stop or deadline cancels only the non-consuming readiness wait, never the reader or a dequeue, and `recv?` removes the buffered outcome atomically with `takeReady` only after readiness wins. A cancelled caller read therefore consumes nothing. `publish` parks while the slot is occupied and never overwrites; `close` is idempotent, refuses later publication, wakes parked takers, readiness waiters and publishers, and leaves a buffered outcome takeable before reporting `.closed`. The slot's public operations are `new`, `publish`, `close`, `recv?`; the parking `take` is private because `recv?` is the only safe consumer, and `readyCount` is a diagnostic for the runtime contract rather than carrier surface:

   ```lean
   ReadSlot.new       : IO ReadSlot
   ReadSlot.publish   : ReadSlot → Except LeanIn.Net.Error (Option ByteArray) →
                        Task.EAsync LeanIn.Net.Error Unit
   ReadSlot.close     : ReadSlot → IO Unit
   ReadSlot.readyCount : ReadSlot → IO Nat     -- diagnostic, not carrier surface
   ReadSlot.recv?     : ReadSlot → Runtime.Hooks → Runtime.Clock →
                        Task.Task Unit → Option Std.Time.Millisecond.Offset →
                        Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))
   ```

   `ReadSlot.recv?` races the readiness wait against the caller's stop handle and, when a deadline is given, a clock-sleep watcher, and nothing else. Its result keeps the three read outcomes distinct: outer `none` is the caller's stop, `some none` is end of stream, `some (some bytes)` is data; expiry is `.error .deadline` and a closed slot `.error .closed`. The runtime contract `tests/transport-slot-contract.sh` drives these outcomes through `controls --transport-slot-contract` on a harness clock; the compile-time witness pins the signatures. If a real `Selector` is chosen instead, it becomes G0 work and an inbound edge for N2, N4 and N5.

1. **Transport shape.** Landed as `LeanIn.Net.Transport`, a record with `recv`, `sendAll`, `recv?`, `close`, and an optional `recvSized?` capability, mirroring `Std.Http.Transport`'s shape with that one optional addition. A record rather than a typeclass: one dictionary passed explicitly, no instance-search interaction across three modules.

   ```lean
   structure Transport (α : Type) where
     recv : α → UInt64 → Task.EAsync LeanIn.Net.Error (Option ByteArray)
     sendAll : α → Array ByteArray → Task.EAsync LeanIn.Net.Error Unit
     recv? : Runtime.Hooks → Runtime.Clock → α →
       Task.Task Unit → Option Std.Time.Millisecond.Offset →
       Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))
     close : α → Task.EAsync LeanIn.Net.Error Unit
     recvSized? : Option (Runtime.Hooks → Runtime.Clock → α → UInt64 →
       Task.Task Unit → Option Std.Time.Millisecond.Offset →
       Task.EAsync LeanIn.Net.Error (Option (Option ByteArray))) := none
   ```

   `Hooks` and `Clock` are explicit rather than hidden: the cancelable read races LeanIn tasks, so it needs the runtime's registration bookkeeping and the caller's own clock. The carrier's `recv` owns the read size, so `recv?` takes no size argument. The optional `recvSized?` is additive: it keeps the same stop/deadline/result shapes and treats the size as a maximum returned chunk, normalizing zero and values above 65,536 to the cap. TCP and TLS provide it and retain any unreturned suffix; a transport that does not provide it makes an explicit size an explicit refusal, never a silent unsized read.

1. **TLS error taxonomy.** Landed as `LeanIn.Net.Tls.Config` and `LeanIn.Net.Tls.Error`, copied from `Nats.Transport.TLS`: `connect message`, `timeout`, `io message`. Not the six classes in requirements §3.3, because the consumer classifies on three. A carrier's own `IO.Error` maps through the shared `LeanIn.Net.Error.ofIO` (`.io` with the message preserved), so carriers do not each write their own fold. The transport record reports on the general channel:

   ```lean
   inductive LeanIn.Net.Error where
     | connect (message : String)
     | dns (message : String)
     | deadline
     | cancelled
     | busy
     | closed
     | io (message : String)

   structure LeanIn.Net.Tls.Config where
     caFile : Option System.FilePath := none
     deriving Inhabited

   inductive LeanIn.Net.Tls.Error where
     | connect (message : String)
     | timeout
     | io (message : String)
     deriving Repr, BEq, DecidableEq
   ```

1. **`Tcp.Client` handoff.** Landed as one public exclusive claim (read and write) that `Tls.start` takes, so a pre-upgrade caller cannot keep reading the socket:

   ```lean
   def LeanIn.Net.Tcp.claim (c : Client) :
       Task.EAsync LeanIn.Net.Error LeanIn.Runtime.Conn
   ```

   The admission bits stay private; the claim is the only new public operation. A closed or shut-down client refuses with `.closed`, an active read, an active write, or an earlier claim with the typed `.busy`, and after a claim `recv`, `send`, `sendAll` and `shutdown` refuse further socket work while `close` stays available and idempotent. Behavior for an unclaimed client is unchanged.

1. **WebSocket ownership.** The WebSocket layer is external (`sc-http-lean` provides it); no LeanIn WebSocket module or implementation decision is recorded here. W1–W8 are the NATS client's acceptance for `ws://` and `wss://`, owned and run outside LeanIn. N5 depends on no LeanIn workstream; N6 composes it with N2/N4.

A few smaller ones belong here because they cross workstreams:

- The generated CA and TLS fixture live in one place (`tests/tls-fixture*`), owned by N4.
- `lakefile.lean` and `LeanIn/Net.lean` are append points for N2, N4 and N7; merge order N2 → N3 → N4 → N7 keeps even those rebases trivial. They are not gates.
- `LeanIn/Exe/TcpClient.lean` belongs to N2; the claim's contract (C1) gets its own executable rather than a second mode there. `LeanIn/Test/Control.lean` belongs to N3 for this wave; no other workstream adds a mode there. This plan file belongs to the coordinating session: a workstream reports gate evidence rather than editing it.

## 7. Out of scope

Requirements §6 stands unchanged: no Unix-domain sockets, MQTT, reconnect/replay, mTLS, WebSocket extensions, HTTP/2 or 3, QUIC, proxies. No change to the server, HTTP path, or proofs except where a shared primitive is genuinely extended, and every such extension keeps its existing controls green — `c/netuv.c`'s IPv4 path and the raw-registry check are the ones N2a and N2 touch.

## 8. Updating this plan

A gate is marked met when its artifact is on the default branch and the evidence command in §3 has passed there; record the PR and the command in the status table. A gate never goes from met back to open, and is never marked met from an unmerged branch. A workstream may be half-done while a gate is met: the gate is the artifact a dependent workstream needs, not the whole deliverable. When a workstream discovers a dependency this file does not name, add the edge and the gate here first, so the next start decision is made from the graph.

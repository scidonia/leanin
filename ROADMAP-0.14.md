# 0.14.0: stream abstraction and pinning

`ROADMAP.md` remains the 0.13.0 release record; this file is the 0.14.0 plan.

0.14.0 gives LeanIn one connected-stream interface and proves it with primitives the library already needs:
pipes, their listeners, and subprocess stdio. It also finishes the accept-time ownership work: a connection can be
pinned to the carrier that accepted it, or moved to a chosen carrier before its first read or write.

The stream interface is deliberately smaller than a protocol library. It carries `read`, `write`, `flush` and
`close` over the carrier's own error type; buffering is a wrapper over it, and framing and codecs stay outside the
library. The capability split keeps a connected stream separate from a listener and a connector, so a transport
only implements what it actually has.

The pinning work is split at the safe boundary. Before any I/O, a connection may move to another loop by
duplicating its descriptor and letting the target loop adopt it; after I/O, migration is out of scope because it
requires draining buffers, completions and pending writes. The accepted connection stays on the carrier that owns
the listener unless the caller explicitly re-homes it.

## Items

1. **Connected-stream contract.** The interface itself, with TCP and pinned-client instances, a fake, and a
   test-only consumer.
2. **Buffered read.** One retention rule for an over-delivered suffix.
3. **Buffered write.** Accumulation across calls, threshold or explicit flush, and a close that flushes or fails.
4. **Listener and connector capabilities.** The connected stream, listener and connector are separate; datagrams
   are a sibling contract and are not forced into the stream.
5. **Pipe streams and pair adoption.** `uv_pipe` streams plus pair creation and adoption, with EOF, half-close and
   backpressure.
6. **Unix-socket listener and client.** The listener and connector capabilities over pipes.
7. **Subprocess and stdio.** Spawn, exit/signal/spawn-failure, kill/reap, and stdin/stdout/stderr as pipe streams.
8. **Pin at accept.** An accepted connection can be pinned to its accepting carrier before its body starts.
9. **Rehome before first I/O.** An accepted connection can move to a chosen target loop by duplicate-and-adopt.
10. **Timer-wheel wake fix.** The two wake wrappers stop returning an `IO` envelope where `Unit` is bound.

R1 also adds a minimal `Io.Conn.pinsOwner?` accessor so its wrapper can refuse a directly group-accepted connection; `LeanIn/Runtime/Io.lean` is consequently part of R1 and shared with the pipe and rehome work.

Framing, codecs, TLS, datagrams, Windows, and post-I/O migration remain downstream or out of scope.

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#user",
      "reason": "PA5 needs the Conn pinned marker to refuse a direct group-accepted Conn; user authorized a minimal Io.Conn.pinsOwner? accessor and R1 ownership of LeanIn/Runtime/Io.lean.",
      "changes": [
        {
          "item": "R1",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Exe/PinAcceptTest.lean",
            "tests/pin-accept.md",
            "tests/pin-accept.sh",
            "lakefile.lean"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Exe/PinAcceptTest.lean",
            "tests/pin-accept.md",
            "tests/pin-accept.sh",
            "lakefile.lean"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 3,
      "source": "#steering:2026-12-13T16:30:00Z",
      "reason": "The new public BufReader must be reachable through the LeanIn.Net umbrella; Main authorized the single append-only import in LeanIn/Net.lean for N2.",
      "changes": [
        {
          "item": "N2",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Net/BufReader.lean",
            "LeanIn/Exe/BufReaderTest.lean",
            "tests/buf-reader.md",
            "tests/buf-reader.sh",
            "lakefile.lean"
          ],
          "to": [
            "LeanIn/Net/BufReader.lean",
            "LeanIn/Net.lean",
            "LeanIn/Exe/BufReaderTest.lean",
            "tests/buf-reader.md",
            "tests/buf-reader.sh",
            "lakefile.lean"
          ],
          "basis": "shared-surface"
        }
      ]
    }
  ],
  "collector": "dag/0.14",
  "base": "origin/main",
  "merge": "squash",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [
    {
      "id": "STREAM",
      "name": "connected stream",
      "owner": "N1",
      "surface": [
        "LeanIn/Net/Transport.lean"
      ]
    },
    {
      "id": "CAPS",
      "name": "listener and connector capabilities",
      "owner": "N4",
      "surface": [
        "LeanIn/Net/Capability.lean"
      ]
    },
    {
      "id": "PIPE",
      "name": "pipe streams",
      "owner": "N5",
      "surface": [
        "LeanIn/Net/Pipe.lean"
      ]
    },
    {
      "id": "PIN",
      "name": "accept-boundary pinning",
      "owner": "R1",
      "surface": [
        "LeanIn/Runtime/Net.lean"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "N1",
      "title": "Connected-stream contract",
      "outcome": "A carrier is used through one error-parameterized record of read, write, flush and close; TCP and the pinned client implement it, and a test-only consumer exercises partial reads, writes, flush and close over it.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Net/Transport.lean",
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Exe/StreamContract.lean",
        "tests/stream-contract.md",
        "tests/stream-contract.sh",
        "lakefile.lean"
      ],
      "overlap": "advisory",
      "overlapNote": "lakefile.lean receives one append-only executable stanza; the conductor merges and re-gates.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "test-only stream consumer over TCP and a fake, forcing a partial read, a short write, flush and a refused operation",
        "close flushes buffered plaintext or fails loudly"
      ],
      "commit": "net: add the connected stream contract"
    },
    {
      "id": "N2",
      "title": "Buffered read",
      "outcome": "A buffered reader over the stream contract returns the requested bytes and retains the over-delivered suffix for the next read, with one retention implementation.",
      "dependsOn": [
        "N1"
      ],
      "consumes": [
        "STREAM"
      ],
      "ownedPaths": [
        "LeanIn/Net/BufReader.lean",
        "LeanIn/Exe/BufReaderTest.lean",
        "tests/buf-reader.md",
        "tests/buf-reader.sh",
        "lakefile.lean"
      ],
      "overlap": "advisory",
      "overlapNote": "lakefile.lean receives one append-only executable stanza; the conductor merges and re-gates.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "buffered read contract: an underlying short read, a retained suffix, and EOF",
        "no second suffix-retention implementation is introduced"
      ],
      "commit": "net: buffer reads over the stream contract"
    },
    {
      "id": "N3",
      "title": "Buffered write",
      "outcome": "A buffered writer over the stream contract accumulates writes and submits them on a size threshold or an explicit flush; close flushes or fails loudly.",
      "dependsOn": [
        "N1"
      ],
      "consumes": [
        "STREAM"
      ],
      "ownedPaths": [
        "LeanIn/Net/BufWriter.lean",
        "LeanIn/Exe/BufWriterTest.lean",
        "tests/buf-writer.md",
        "tests/buf-writer.sh",
        "lakefile.lean"
      ],
      "overlap": "advisory",
      "overlapNote": "lakefile.lean receives one append-only executable stanza; the conductor merges and re-gates.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "buffered write contract: threshold flush, explicit flush, and close that flushes or fails",
        "a close failure is observable rather than a silent drop"
      ],
      "commit": "net: buffer writes over the stream contract"
    },
    {
      "id": "N4",
      "title": "Listener and connector capabilities",
      "outcome": "A connected stream, a listener and a connector are separate capabilities; a transport may implement some or all, and a stream-only transport still satisfies the connected-stream contract.",
      "dependsOn": [
        "N1"
      ],
      "consumes": [
        "STREAM"
      ],
      "ownedPaths": [
        "LeanIn/Net/Capability.lean",
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Exe/CapabilityTest.lean",
        "tests/capability.md",
        "tests/capability.sh",
        "lakefile.lean"
      ],
      "overlap": "advisory",
      "overlapNote": "lakefile.lean receives one append-only executable stanza; the conductor merges and re-gates.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "TCP listener accepts a client through the listener capability and a connector reaches it",
        "a stream-only fake satisfies the stream contract without naming listen or connect"
      ],
      "commit": "net: split listener and connector capabilities"
    },
    {
      "id": "N5",
      "title": "Pipe streams and pair adoption",
      "outcome": "A pipe stream implements the connected-stream contract, and a pair of pipe ends can be created and each adopted on a chosen loop, with EOF, half-close, close ownership and backpressure defined.",
      "dependsOn": [
        "N1"
      ],
      "consumes": [
        "STREAM"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Net/Pipe.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Exe/PipeTest.lean",
        "tests/pipe.md",
        "tests/pipe.sh",
        "lakefile.lean"
      ],
      "overlap": "serialize",
      "overlapNote": "c/netuv.c and LeanIn/Runtime/Io.lean are shared with R2 and F1; the conductor lands this component in item-id order.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "socketpair byte contract: partial reads, EOF, half-close, close ownership, and a write that backpressures",
        "each end is owned by the loop it was opened on"
      ],
      "commit": "net: add pipe streams and pair adoption"
    },
    {
      "id": "N6",
      "title": "Unix-socket listener and client",
      "outcome": "A Unix-domain listener and client use the pipe stream and the listener/connector capabilities, with accept and connect completing on the loop that owns the socket.",
      "dependsOn": [
        "N4",
        "N5"
      ],
      "consumes": [
        "CAPS",
        "PIPE"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Net/Pipe.lean",
        "LeanIn/Exe/PipeListenerTest.lean",
        "tests/pipe-listener.md",
        "tests/pipe-listener.sh",
        "lakefile.lean"
      ],
      "overlap": "serialize",
      "overlapNote": "c/netuv.c and LeanIn/Net/Pipe.lean are shared with N5, which this item depends on.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "Unix-socket listen/connect contract against a local fixture",
        "the accepted connection and its body start on the loop that accepted it"
      ],
      "commit": "net: add Unix-socket listeners and clients"
    },
    {
      "id": "N7",
      "title": "Subprocess and stdio",
      "outcome": "A child process can be spawned, observed through its exit status or signal, killed and reaped, with stdin, stdout and stderr exposed as pipe streams.",
      "dependsOn": [
        "N5"
      ],
      "consumes": [
        "PIPE"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Net/Process.lean",
        "LeanIn/Exe/ProcessTest.lean",
        "tests/process.md",
        "tests/process.sh",
        "lakefile.lean"
      ],
      "overlap": "serialize",
      "overlapNote": "c/netuv.c is shared with N5, which this item depends on.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "spawn failure, exit status and signal are distinguishable",
        "stdio round-trip over the pipe streams; kill and reap do not leak the child"
      ],
      "commit": "proc: spawn processes with pipe stdio"
    },
    {
      "id": "R1",
      "title": "Pin at accept",
      "outcome": "An accepted connection can be pinned to the carrier that accepted it before its body starts, with an owner check that refuses a foreign step.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Exe/PinAcceptTest.lean",
        "tests/pin-accept.md",
        "tests/pin-accept.sh",
        "lakefile.lean"
      ],
      "overlap": "advisory",
      "overlapNote": "lakefile.lean receives one append-only executable stanza; the conductor merges and re-gates.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "pin-at-accept contract: the body and its completions stay on the accepting carrier",
        "a foreign step is refused before socket work"
      ],
      "commit": "runtime: pin accepted connections on their carrier"
    },
    {
      "id": "R2",
      "title": "Rehome before first I/O",
      "outcome": "An accepted connection can be moved to a chosen target loop before any read or write by duplicating its descriptor and adopting it on the target, with the old handle consumed and loud refusals on a stopped or full target.",
      "dependsOn": [
        "R1"
      ],
      "consumes": [
        "PIN"
      ],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Exe/RehomeTest.lean",
        "tests/rehome.md",
        "tests/rehome.sh",
        "lakefile.lean"
      ],
      "overlap": "serialize",
      "overlapNote": "c/netuv.c and LeanIn/Runtime/Io.lean are shared with N5 and F1; the conductor lands this component in item-id order.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "pre-I/O rehome contract: the target loop owns and services the connection",
        "a rehome after I/O, a stopped target, and a duplicate failure are refused or reported loudly"
      ],
      "commit": "runtime: rehome accepted sockets before first I/O"
    },
    {
      "id": "F1",
      "title": "Timer-wheel wake fix",
      "outcome": "The two timer-wheel wake wrappers return a unit BaseIO result instead of allocating and returning an IO result envelope.",
      "dependsOn": [],
      "ownedPaths": [
        "c/netuv.c",
        "LeanIn/Runtime/Io.lean",
        "tests/timer-wheel-wake.sh"
      ],
      "overlap": "serialize",
      "overlapNote": "c/netuv.c and LeanIn/Runtime/Io.lean are shared with N5 and R2; this item lands first in the component.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "focused check: both wake wrappers are bound as BaseIO Unit and no IO envelope is constructed"
      ],
      "commit": "netuv: stop allocating on the timer-wheel wake"
    }
  ]
}
```

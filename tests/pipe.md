# Pipe-pair contract

The subject is `LeanIn.Net.Pipe`, the local pipe-pair surface built on `socketpair(AF_UNIX, SOCK_STREAM)`:
`Pipe.pair` creates one pair whose two ends are returned unadopted, and `Pipe.End.adopt` gives one end to the
carrier loop selected for it, returning a `Runtime.Conn` that lives in that loop's native context.
`Pipe.connectedStream` is the public `ConnectedStream IO.Error Runtime.Conn` adapter over an adopted end, so the
caller reads or writes that endpoint as an ordinary connected stream. The test-only `pipeTest` executable is the
downstream consumer these scenarios drive. It prints one structured stdout `pipe|...` record per observation,
and `tests/pipe.sh` parses the named fields and owns the assertions.

On a fresh checkout, build the test executable before running any scenario:
`nix develop -c lake build pipeTest`.

Run one scenario with `nix develop -c bash tests/pipe.sh C1`, `C2`, `C3`, `C4`, `C5`, `C6`, `C7`, `C8`, `C9`,
`C10` or `C11` from the repository root. The script's exit status classifies the run exactly:

| status | classification |
| --- | --- |
| `0` | the scenario passed |
| `1` | the scenario's own `Then` failed: an adoption, write, shutdown, read, flush, close or unused-end disposal refusal, a read error, or a missing, repeated, malformed or empty `pipe` record or required field, or a reported endpoint/loop, source/read, end-of-stream, close/release, direction, backpressure/pending/resumed, repeat-adoption/refusal, unused-end disposal/end-of-stream, spent-end disposal/repeat, flush refusal/result-context, context-free/adoption-settlement or close-error/descriptor relation that does not hold |
| `2` | setup failed: the build executable is missing, the subject could not establish its premise (an absent scenario mode, two selected loops that did not report distinct native contexts and owner threads, or a C11 adoption that had already settled before the free call), or GNU `timeout` could not run the subject (its own statuses `125`-`127`) |
| `124` | the subject outlived the bounded invocation: the subject watchdog expired |
| `137` | the subject was terminated by `SIGKILL` |

`124` and `137` are neither a `Then` failure nor a setup failure: the subject produced no complete record set to
assert against, and the fixture reports the expiry on stderr as `pipe-contract: WATCHDOG EXPIRED` (SIGKILL as
`pipe-contract: TERMINATED`) rather than folding it into a contract outcome. The invocation is bounded by
`LEANIN_WATCHDOG` seconds (default `60`).

## The executable

`pipeTest c1` starts two carrier loops on two dedicated threads. Each thread creates, bootstraps and registers its
own loop, publishes that loop, and then drives it; the driving thread, which owns neither selected loop, creates
one pair and adopts one end on each selected loop in turn. The executable reports what the public operations
returned and asserts no relation itself. Records, one line each and flushed:

* `pipe|pair|ends=2` — both ends of one freshly created pair were created.
* `pipe|adopt|caller=<tid>|first=a|second=b` — the thread that adopted both ends, and the adoption order.
* `pipe|loop|name=<a|b>|tid=<n>|ctx=<n>` — each selected loop's owner thread and native context handle.
* `pipe|end|name=<a|b>|ctx=<n>` — the native context each adopted endpoint's slot actually lives in.

The endpoint context is read through `Runtime.Conn.nativeContext?`, whose shim query locates the connection
identity in the live connection table and answers with the context that owns that slot. It therefore reports where
the endpoint was opened, not a loop argument a caller stored beside it. A refusal before both ends are adopted
prints `pipeTest|c1|error=<text>` on stderr and exits 1. A premise the scenario cannot express — the two selected
loops sharing a native context or an owner thread — is a setup failure and exits 2.

`pipeTest c2` creates one fresh pair, adopts both ends on their selected loops, writes the fixed 32-byte payload
through the peer end's `Pipe.connectedStream` adapter, and then reads the opposite adopted end through the same
adapter with successive calls capped at five bytes. It reports the write and each read:

* `pipe|write|bytes=<hex>|accepted=<decimal>` — the exact payload the peer end wrote, hex-encoded, and the decimal
  cumulative total accepted across the completed write-all operation that supplied the full payload through the
  peer's public stream adapter.
* `pipe|read|index=<decimal>|bytes=<hex>` — one successive read from the receiving end, in call order, with its
  zero-based decimal index and the hex of the chunk it returned.

A refusal before the payload is written or read prints `pipeTest|c2|error=<text>` on stderr and exits 1.

`pipeTest c3` creates one fresh pair, adopts both ends on their selected loops, writes the same fixed 32-byte
payload through the peer end's `Pipe.connectedStream` adapter, shuts down only that end's sending direction
through `Runtime.Io.shutdown`, and then reads the opposite adopted end through the same adapter with successive
calls capped at five bytes until the read reports end of stream. It reports the write, each read, and one
end-of-stream summary:

* `pipe|write|bytes=<hex>|accepted=<decimal>` — the exact payload the peer end wrote, hex-encoded, and the decimal
  cumulative total accepted across the completed write-all operation that supplied the full payload through the
  peer's public stream adapter.
* `pipe|read|index=<decimal>|bytes=<hex>` — one successive read from the receiving end, in call order, with its
  zero-based decimal index and the hex of the chunk it returned.
* `pipe|eof|after=<decimal>|chunks=<decimal>` — the cumulative bytes the receiving adapter returned before it
  reported end of stream, and the decimal number of `pipe|read` records that preceded the summary.

A refusal before the payload is written, the sending direction is shut down, or end of stream is read prints
`pipeTest|c3|error=<text>` on stderr and exits 1. An empty read chunk, a chunk beyond the requested cap, end of
stream before the accepted bytes arrived, or no end of stream within the bounded read budget is likewise reported
there and exits 1; that budget is a driver bound rather than a clock.

`pipeTest c4` creates one fresh pair, adopts both ends on their selected loops, writes the fixed 32-byte forward
payload through the caller end's `Pipe.connectedStream` adapter, shuts down only that end's sending direction
through `Runtime.Io.shutdown`, reads the forward payload on the peer end through its adapter, writes the distinct
fixed 32-byte reverse payload through the peer end's adapter, and reads the reverse payload on the caller end
through the same adapter whose sending direction it shut down. It reports both writes, the shutdown, and every
read on each direction:

* `pipe|write|dir=forward|bytes=<hex>|accepted=<decimal>` — the exact forward payload the caller end wrote,
  hex-encoded, and the decimal cumulative total accepted across the completed write-all operation that supplied
  the full payload through the caller's public stream adapter.
* `pipe|shutdown|end=caller|dir=send` — the caller end's sending direction was shut down through
  `Runtime.Io.shutdown` and its completion awaited.
* `pipe|read|dir=forward|index=<decimal>|bytes=<hex>` — one successive read from the peer end, in call order, with
  its zero-based decimal index and the hex of the chunk it returned.
* `pipe|write|dir=reverse|bytes=<hex>|accepted=<decimal>` — the exact reverse payload the peer end wrote,
  hex-encoded, and the decimal cumulative total accepted across the completed write-all operation that supplied
  the full payload through the peer's public stream adapter.
* `pipe|read|dir=reverse|index=<decimal>|bytes=<hex>` — one successive read from the caller end, in call order,
  with its zero-based decimal index and the hex of the chunk it returned.

A refusal before the forward payload is written, the caller's sending direction is shut down, the forward payload
is read back, the reverse payload is written, or the reverse payload is read — an adoption, write, shutdown or
read failure, or an early end of stream where bytes were expected — prints `pipeTest|c4|error=<text>` on stderr
and exits 1. An empty read chunk or a chunk beyond the requested cap is likewise reported there and exits 1.

`pipeTest c5` creates one fresh pair, adopts the caller end and the peer end on their selected loops, and reads
each adopted end's live-slot context through `Runtime.Conn.nativeContext?` before closing anything. It then closes
the caller end through `Pipe.connectedStream.close` (which delegates to `Runtime.Io.closeWait`), awaits that close
completion, and reads the shim's slot lookup for both ends; it next closes the peer end the same way and reads the
peer's slot lookup again. It reports the two selected loops, each end's actual live-slot context, and each close
and release:

* `pipe|loop|name=<caller|peer>|tid=<n>|ctx=<n>` — each selected loop's owner thread and native context handle.
* `pipe|end|name=<caller|peer>|ctx=<n>` — the native context each adopted end's slot actually lives in, read
  before that end's close.
* `pipe|close|name=<caller|peer>|ctx=<n>` — the end whose close completed, and the context its slot named.
* `pipe|released|name=<caller|peer>|ctx=<n>|slot=<none|ctx=<n>>` — after that end's close completion, the slot
  the shim's lookup answered for the same end identity: `none` once the slot is no longer found, or the context
  a still-live slot names.
* `pipe|live|name=peer|ctx=<n>|slot=ctx=<n>` — the peer end's slot lookup between the caller's close and the
  peer's own close.

A refusal before either end is adopted, either live context is read, or either close completes — an adoption
failure, a close refusal, a slot that still names a context after its own close completed, or a peer slot
released or moved by the caller's close — prints `pipeTest|c5|error=<text>` on stderr and exits 1. An
indistinct-loop premise is a setup failure and exits 2.

## C1 — a pair has two independently adoptable ends, each owned by the loop selected for it

**Actor:** a downstream Lean application caller using the test-only `pipeTest` executable, which selects two
carrier loops on two dedicated threads and creates and adopts the pair from a third thread that owns neither.

**Boundary:** the supported shell contract command, which launches the executable's `c1` mode; the scenario does
not call `Pipe.pair`, `Pipe.End.adopt`, or any record function itself.

**Given:** two carrier loops, each created, bootstrapped and registered on its own dedicated thread, with distinct
native contexts and distinct owner thread ids; one fresh pipe pair; and one adoption of each end on the loop
selected for that end. The adopting thread is not the owner of either loop.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C1`.

**Then:** the six declared records are the executable's complete stdout, each appearing exactly once with its
declared field shape, and these relations hold:

* the pair record reports `ends=2`, so the one created pair exposed both ends and both were adopted;
* the adoption record reports one decimal caller thread id, with `first=a` and `second=b`;
* loop `a` and loop `b` each report one decimal owner thread id and one decimal native context; the two contexts
  differ and the two thread ids differ;
* end `a`'s reported context equals loop `a`'s native handle and end `b`'s reported context equals loop `b`'s
  native handle, so each adopted end's actual live-slot context is the loop selected for it, not the other loop
  and not the adoption caller;
* end `a`'s and end `b`'s reported contexts differ; and
* the adopting caller's thread id differs from both loops' owner thread ids.

The fixture re-checks each loop's distinctness from the parsed records rather than trusting the executable's own
premise. A `nativeContext?` result of `none`, printed as `-`, fails the endpoint-to-loop equality as the
scenario's `Then`; it is not a setup failure. A missing, repeated, malformed or empty record or field likewise
fails the `Then`.

**Limits:** the scenario observes the public adoption result and the live-slot context of each returned
connection. It does not inspect the shim's descriptor table, prove descriptor ownership, or establish native
buffer lifetime; those remain implementation properties. The fixture reaches no external network, service, model,
or live clock, and uses only the local pair and the executable's staged records.

## C2 — partial reads preserve the peer-written byte sequence

**Actor:** a downstream Lean application caller using the test-only `pipeTest` executable, which creates one
fresh local pair, adopts both ends, writes on the peer end through the public `Pipe.connectedStream` adapter, and
reads on the opposite adopted end through the same adapter.

**Boundary:** the supported shell contract command, which launches the executable's `c2` mode; the scenario does
not call `Pipe.pair`, `Pipe.End.adopt`, `Pipe.connectedStream`, or any record function itself.

**Given:** one fresh local pipe pair; both ends adopted on their selected loops; the peer's end used through the
public `LeanIn.Net.Pipe.connectedStream : ConnectedStream IO.Error Runtime.Conn` adapter to write the fixed
32-byte payload `00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef`; and the opposite adopted end
used through the same adapter to read with successive calls capped at five bytes. No external network, service,
model, or live clock.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C2`.

**Then:** the executable's complete stdout is one `pipe|write|bytes=<hex>|accepted=<decimal>` source record and
the ordered `pipe|read|index=<decimal>|bytes=<hex>` records, each appearing exactly once with its declared field
shape, and these relations hold:

* the source record's `bytes` field is the exact 32-byte peer-write payload, hex-encoded, and its `accepted` field
  equals that payload's 32 bytes;
* each read record's `index` field is its zero-based successive read position and its `bytes` field is a nonempty,
  even-length lowercase hex chunk of at most five bytes, and the indices are exactly `0..n-1` in stdout order with
  no gap, repeat, or reordering;
* at least two read records are present, so the observation contains more than one successive read; and
* concatenating the read chunks in record order yields exactly the source record's payload, so the peer-written
  bytes are neither lost, duplicated nor reordered.

The fixture parses these fields structurally and binds the source record's payload and accepted count to the
concatenated read result; a missing, repeated, malformed or empty record or field fails the `Then`, as does a
source payload other than the declared value, an accepted count other than the payload's 32 bytes, a chunk larger
than the five-byte read cap, or fewer than two read records.

**Limits:** the scenario observes the bytes the public adapter's write reported and the bytes successive reads on
the opposite adopted end returned. It does not inspect a native read buffer, prove a particular per-read chunk
length, or establish backpressure or EOF behaviour; those are separate outcomes. The fixture reaches no external
network, service, model, or live clock, and uses only the local pair and the executable's staged records.

## C3 — end of stream follows the peer's final bytes

**Actor:** a downstream Lean application caller using the test-only `pipeTest` executable, which creates one
fresh local pair, adopts both ends, writes on the peer end through the public `Pipe.connectedStream` adapter,
shuts down only that end's sending direction through `Runtime.Io.shutdown`, and reads the opposite adopted end
through the same adapter until it reports end of stream.

**Boundary:** the supported shell contract command, which launches the executable's `c3` mode; the scenario does
not call `Pipe.pair`, `Pipe.End.adopt`, `Pipe.connectedStream`, `Runtime.Io.shutdown`, or any record function
itself.

**Given:** one fresh local pipe pair; both ends adopted on their selected loops; the peer's end used through the
public `LeanIn.Net.Pipe.connectedStream : ConnectedStream IO.Error Runtime.Conn` adapter to write the fixed
32-byte payload `00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef`; that end's sending direction
shut down through `Runtime.Io.shutdown`, leaving the end open to receive; and the opposite adopted end used
through the same adapter to read with successive calls capped at five bytes until end of stream. No external
network, service, model, or live clock.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C3`.

**Then:** the executable's complete stdout is one `pipe|write|bytes=<hex>|accepted=<decimal>` source record,
the ordered `pipe|read|index=<decimal>|bytes=<hex>` records, and exactly one final
`pipe|eof|after=<decimal>|chunks=<decimal>` summary, each appearing exactly once with its declared field shape,
and these relations hold:

* the source record's `bytes` field is the exact 32-byte peer-write payload, hex-encoded, and its `accepted` field
  equals that payload's 32 bytes;
* each read record's `index` field is its zero-based successive read position and its `bytes` field is a nonempty,
  even-length lowercase hex chunk, and the indices are exactly `0..n-1` in stdout order with no gap, repeat, or
  reordering;
* concatenating the read chunks in record order yields exactly the source record's payload, so the peer's final
  bytes are neither lost, duplicated nor reordered;
* the end-of-stream summary is the last record on stdout, after every read record, and no other end-of-stream
  summary appears;
* the summary's `after` field equals the source payload's 32 bytes and the total bytes the read chunks delivered,
  and its `chunks` field equals the number of read records that preceded it, so end of stream follows delivery of
  every byte rather than replacing it or arriving instead of the data.

The fixture parses these fields structurally and binds the source record's payload and accepted count to the
concatenated read result, and the end-of-stream summary's counts to that result and to the read record count. A
missing, repeated, malformed or empty record or field fails the `Then`, as does a source payload other than the
declared value, an accepted count other than the payload's 32 bytes, a non-contiguous read index, a chunk that is
not nonempty even-length lowercase hex, read chunks that do not reconstruct the payload, an end-of-stream
summary that is absent, repeated or not the final record, an `after` count other than the delivered total, or a
`chunks` count that does not equal the preceding read records. A read, write or shutdown refusal is the scenario's
`Then` failure, reported by the subject's nonzero exit. The fixture prescribes neither a particular read chunk
size nor a particular read count.

**Limits:** the scenario observes the bytes the public adapter returned and the end-of-stream report that followed
them. It does not inspect a native read buffer, prove a particular per-read chunk length, or establish how the
shutdown reaches the peer below the public adapter; those remain implementation properties. The fixture reaches
no external network, service, model, or live clock, and uses only the local pair and the executable's staged
records.

## C4 — shutting down one end's sending direction leaves its receiving direction usable

**Actor:** a downstream Lean application caller using the test-only `pipeTest` executable, which creates one
fresh local pair, adopts both ends, writes on the caller end through the public `Pipe.connectedStream` adapter,
shuts down only that end's sending direction through `Runtime.Io.shutdown`, reads on the peer end, writes on the
peer end, and reads the reverse payload on the caller end through the same adapter.

**Boundary:** the supported shell contract command, which launches the executable's `c4` mode; the scenario does
not call `Pipe.pair`, `Pipe.End.adopt`, `Pipe.connectedStream`, `Runtime.Io.shutdown`, or any record function
itself.

**Given:** one fresh local pipe pair; both ends adopted on their selected loops; the caller's end used through the
public `LeanIn.Net.Pipe.connectedStream : ConnectedStream IO.Error Runtime.Conn` adapter to write the fixed
32-byte forward payload `00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef` and then shut down only
its sending direction through `Runtime.Io.shutdown`, leaving that same end open to receive; the peer's end used
through its own adapter to read the forward payload and to write the distinct fixed 32-byte reverse payload
`0123456789abcdeffedcba98765432100123456789abcdeffedcba9876543210`; and the caller's end used through the same
adapter to read with successive calls capped at five bytes. No external network, service, model, or live clock.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C4`.

**Then:** the executable's complete stdout is, in printed order, exactly one forward
`pipe|write|dir=forward|bytes=<hex>|accepted=<decimal>` source record, exactly one
`pipe|shutdown|end=caller|dir=send` marker, one or more forward
`pipe|read|dir=forward|index=<decimal>|bytes=<hex>` records, exactly one reverse
`pipe|write|dir=reverse|bytes=<hex>|accepted=<decimal>` source record, and one or more reverse
`pipe|read|dir=reverse|index=<decimal>|bytes=<hex>` records, each with its declared field shape, and these
relations hold:

* the forward source record's `bytes` field is the exact 32-byte forward payload, hex-encoded, and its `accepted`
  field equals that payload's 32 bytes; the reverse source record's `bytes` field is the exact distinct 32-byte
  reverse payload, hex-encoded, and its `accepted` field equals that payload's 32 bytes;
* each read record's `index` field is its zero-based successive read position within its direction and its `bytes`
  field is a nonempty, even-length lowercase hex chunk, and, per direction, the indices are exactly `0..n-1` in
  stdout order with no gap, repeat, or reordering;
* the shutdown marker appears exactly once, between the forward source record and the first forward read record,
  and the forward reads precede the reverse source record, which precedes every reverse read;
* concatenating the forward read chunks in record order yields exactly the forward source record's payload, and
  concatenating the reverse read chunks in record order yields exactly the reverse source record's payload, so
  the caller's still-open receiving direction delivered the peer's bytes after the caller's sending direction was
  shut down; and
* the forward source record's `accepted` count equals the total bytes the forward read chunks delivered, and the
  reverse source record's `accepted` count equals the total bytes the reverse read chunks delivered.

The fixture parses these fields structurally and binds each source record's payload and accepted count to that
direction's concatenated read result; a missing, repeated, malformed, empty or out-of-order record or field fails
the `Then`, as does a source payload other than that direction's declared value, an accepted count other than the
payload's 32 bytes, a non-contiguous read index, a chunk that is not nonempty even-length lowercase hex, read
chunks that do not reconstruct their direction's payload, a shutdown marker that is absent, repeated or not
between the forward source and the forward reads, or a source or read record that appears outside its printed
position. A read, write or shutdown refusal is the scenario's `Then` failure, reported by the subject's nonzero
exit. The fixture prescribes neither a particular read chunk size nor a particular read count.

**Limits:** the scenario observes the bytes each public adapter returned, the peer's read of the forward payload
after the caller's sending direction closed, and the caller's still-open receiving direction delivering the
peer's bytes. It does not inspect a native read buffer, prove a particular per-read chunk length, or establish
how the shutdown reaches the shim below the public adapter; those remain implementation properties. The fixture
reaches no external network, service, model, or live clock, and uses only the local pair and the executable's
staged records.

## C5 — each adopted end is closed by the loop that owns it, and closing one end does not close the other

**Actor:** a downstream Lean application caller using the test-only `pipeTest` executable, which creates one fresh
local pair, adopts each end on its selected loop, reads each end's live-slot context, closes the caller end
through the public `Pipe.connectedStream` adapter (whose `close` delegates to `Runtime.Io.closeWait`), then closes
the peer end the same way.

**Boundary:** the supported shell contract command, which launches the executable's `c5` mode; the scenario does
not call `Pipe.pair`, `Pipe.End.adopt`, `Pipe.connectedStream`, `Runtime.Io.closeWait`, or any record function
itself.

**Given:** one fresh local pipe pair; the caller end and the peer end adopted on distinct selected loops with
distinct native contexts and distinct owner thread ids; each adopted end's live-slot context read through
`Runtime.Conn.nativeContext?` while both ends are open. No external network, service, model, or live clock.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C5`.

**Then:** the executable's complete stdout is, in printed order, exactly the nine declared records — caller loop,
peer loop, caller end, peer end, caller close, caller released, peer live, peer close, peer released — each
appearing exactly once with its declared field shape, and these relations hold:

* loop caller and loop peer each report one decimal owner thread id and one decimal native context; the two
  thread ids differ and the two contexts differ;
* the caller end's reported context equals loop caller's native handle and the peer end's reported context equals
  loop peer's native handle, so each adopted end's actual live-slot context is the loop selected for it, and the
  two endpoint contexts differ;
* the caller close record's `ctx` equals the caller end's context, and the caller released record's `ctx` equals
  that same context with `slot=none`, so the caller's own close released the caller's slot;
* the peer live record sits between the caller's release and the peer's close, its `ctx` equals the peer end's
  context, and its `slot` is exactly `ctx=<peer end context>`, so closing the caller left the peer's slot live in
  its own original context;
* the peer close record's `ctx` equals the peer end's context, and the peer released record's `ctx` equals that
  same context with `slot=none`, so the peer's own close then released the peer's slot; and
* every `ctx` field the records expose is one decimal native context, so no placeholder or non-numeric value is
  bound as a context.

The fixture parses these fields structurally and binds each endpoint's live context to the loop selected for it,
each close and release record's context to that endpoint's own context, and the peer's intervening live slot to
that same context; a missing, repeated, malformed, empty or out-of-order record or field fails the `Then`, as
does a caller release whose slot is not `none`, a peer live slot that is absent or names a different context, a
peer released slot that is not `none`, an endpoint context other than its selected loop's handle, or caller and
peer loops whose owner threads or contexts are not distinct. A close refusal is the scenario's `Then` failure,
reported by the subject's nonzero exit. No thread id or context value is prescribed.

**Limits:** the scenario observes the native contexts the shim's slot lookup reports and the close completions
the public adapter awaited. It does not inspect the shim's descriptor table, prove descriptor ownership, assert a
callback thread's stack, or establish native buffer lifetime or how the close reaches the peer below the public
adapter; those remain implementation properties. The fixture reaches no external network, service, model, or live
clock, and uses only the local pair and the executable's staged records.

## C6 — a producer backpressures while the receiver stops draining, then completes in order once it resumes

**Actor:** a downstream Lean application caller using the test-only `pipeTest` executable, which creates one fresh
local pair, adopts each end on its selected loop, submits the producer's whole 2 MiB byte-cycle payload as one
write through `Runtime.Io.sendRaw` without waiting for it, submits a zero-length write on the same connection only
to wake the loop rather than as a completion barrier, reads one initial slice on the receiver end through
`Pipe.connectedStream`, takes the owner thread's post-`driveOnce` snapshot after event dispatch to observe the
producer completion's one-shot cell still unset because the bounded pair keeps the write pending until reads
resume, then resumes draining the rest of the payload through the same adapter.

**Boundary:** the supported shell contract command, which launches the executable's `c6` mode; the scenario does
not call `Pipe.pair`, `Pipe.End.adopt`, `Pipe.connectedStream`, `Runtime.Io.sendRaw`, or any record function
itself.

**Given:** one fresh local AF_UNIX socket pair, and C6 configures only the next pair it creates: a private test
helper arms a one-shot setting immediately before that pair, requests `SO_SNDBUF` and `SO_RCVBUF` of 4096 bytes
on both descriptors, and reads each effective value back; pair creation fails and closes both descriptors rather
than falling back to host defaults when any set or query operation errors or an effective value exceeds 65536
bytes. Each end is adopted on a distinct selected loop with a distinct native context and owner thread. The
payload is 2 MiB and its byte at absolute offset `i` is `i mod 256`; the producer submits the whole payload as one
write and does not await it. A zero-length write is submitted after it on the same connection only to wake the
loop: it is not a completion barrier for the earlier write, and the pending observation is the owner thread's
post-`driveOnce` snapshot after event dispatch. The receiver end's adapter reads one initial slice and then
submits no further read until that snapshot is taken. The bounded send and receive buffers hold at most 131072
bytes, and with the shim's 256 KiB native read-ahead and the initial 4096-byte slice at most 397312 payload bytes
are buffered or consumed before user reads resume, strictly below the 2 MiB write, so the write remains
outstanding. That bound is the deterministic premise the scenario tests; the scenario does not claim a portable
exact capacity. No external network, service, model, or live clock is used.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C6`.

**Then:** the executable's complete stdout is, in printed order, one or more
`pipe|read|phase=paused|index=<decimal>|size=<decimal>` records, exactly one
`pipe|pending|size=<decimal>|received=<decimal>` record, one or more
`pipe|read|phase=resumed|index=<decimal>|size=<decimal>` records, exactly one
`pipe|complete|size=<decimal>|accepted=<decimal>` record, exactly one
`pipe|payload|size=<decimal>|digest=<16 lowercase hex>` record, exactly one
`pipe|received|size=<decimal>|digest=<16 lowercase hex>` record, and exactly one final
`pipe|total|received=<decimal>|reads=<decimal>` record, each with its declared field shape, and these relations
hold:

* every read `size` is a positive decimal; a paused read is at most 4096 bytes and a resumed read at most 65536
  bytes; the global read indices, across both phases, are exactly `0..n-1` in stdout order with no gap, repeat,
  or reordering; and every paused read precedes the pending record while every resumed read follows it and
  precedes the completion record;
* `pending.size`, `complete.size`, `complete.accepted`, `payload.size`, `received.size` and `total.received` all
  equal the same 2 MiB payload size;
* `pending.received` equals the sum of the paused read sizes and satisfies `0 < pending.received < payload.size`,
  the resumed read sizes sum to `payload.size - pending.received`, and the paused and resumed sizes together sum
  to the payload size, so the receiver took a nonempty slice while the producer was held and the resumed drain
  delivered exactly the remainder;
* `total.reads` equals the number of paused and resumed read records, so the final count names the reads the
  receiver actually made;
* the payload digest and the received digest are each one 16-digit lowercase hexadecimal field, and they are
  equal, so the sequence the receiver scanned is the sequence the producer wrote; and
* the single completion record, which reports the full payload size and accepted count, follows the pending
  record and every resumed read, so completion is observed after the resumed drain rather than while the
  receiver was paused.

The fixture parses these fields structurally and binds the pending received count to the paused reads, the
completion to the full payload, the resumed total to the remainder, the total read count to the records, and the
received digest to the payload digest. A missing, repeated, malformed, empty, extra or out-of-order record or
field fails the `Then`, as does a nonpositive or over-cap read size, a non-contiguous read index, a pending count
that is not the paused total or not strictly between zero and the payload size, a resumed total other than the
remainder, a completion that is not the full payload, a digest that is not 16 lowercase hex digits or that
differs between the payload and received records, or a total that does not match the reads. A write, read or
wake-write failure is the scenario's `Then` failure, reported by the subject's nonzero exit; the executable reports
its own indistinct-loop premise as a setup failure. The fixture prescribes neither a particular paused read count
nor a particular resumed read count.

**Limits:** the scenario observes the records the executable emitted at the shell boundary: the pending
observation is the owner thread's post-`driveOnce` snapshot of the producer completion's one-shot cell still
unset after dispatch, not the zero-length write's delivery and not an elapsed interval; the zero-length write
only wakes the loop, and its completion is not by itself evidence about the earlier write. The bounded-pair
setup is deterministic for this pair because the helper applies the requested 4096-byte limits, reads each
effective value back, and refuses pair creation rather than defaulting on an error or an effective value above
65536; it is not a claim of a portable exact capacity or a timing bound. The digests summarise the payload and
the received sequence, while the executable's own byte-by-byte cycle check is the direct order and content check,
and a digest is not a mathematical proof against collisions. The scenario observes the same native full-buffer
write and completion path that `Pipe.connectedStream.write` awaits, rather than the adapter's accepted-count
return, which C2 and C4 already exercise. The fixture reaches no external network, service, model, or live clock,
and uses only the local pair and the executable's staged records.

## C7 — a repeated adoption of the same end is refused and leaves the first connection usable

**Actor:** a downstream Lean application caller using the test-only `pipeTest` executable, which creates one
fresh local pair, adopts the left end on caller-selected loop A, offers that same opaque end to `End.adopt` on
loop A a second time, and then exchanges bytes with the peer connection in both directions through the public
`Pipe.connectedStream` adapter.

**Boundary:** the supported shell contract command, which launches the executable's `c7` mode; the scenario does
not call `Pipe.pair`, `Pipe.End.adopt`, `Pipe.connectedStream`, or any record function itself.

**Given:** one fresh local pipe pair; the left end adopted once on loop A, the pair's other end adopted on loop B
as the peer, with distinct native contexts and owner threads; the first connection's forward payload the fixed
32-byte hex sequence `00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef`; the distinct reverse
payload `0123456789abcdeffedcba98765432100123456789abcdeffedcba9876543210`; and a second `End.adopt` of that same
already-adopted left end on loop A, whose refusal the executable records rather than throws. No external network,
service, model, or live clock.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C7`.

**Then:** the executable's complete stdout is, in printed order, exactly one
`pipe|adopt|name=first|result=ok` record, exactly one
`pipe|adopt|name=first|repeat|result=refused|error=<text>` record, exactly one forward
`pipe|write|dir=forward|bytes=<hex>|accepted=<decimal>` source record, one or more forward
`pipe|read|dir=forward|index=<decimal>|bytes=<hex>` records, exactly one reverse
`pipe|write|dir=reverse|bytes=<hex>|accepted=<decimal>` source record, and one or more reverse
`pipe|read|dir=reverse|index=<decimal>|bytes=<hex>` records, each with its declared field shape, and these
relations hold:

* the first adoption reports `result=ok`, so the left end was adopted once and returned a connection;
* the repeat record follows it and reports `result=refused`; a repeat reported as `result=accepted` fails the
  `Then`, as does a missing or duplicate repeat record, and the record has exactly one present, nonempty `error`
  field. The refusal's rendered error text is not part of this contract: the fixture requires that the subject
  reported a refusal with an error, not a particular message;
* the forward source record's `bytes` field is the exact 32-byte forward payload, hex-encoded, and its `accepted`
  field equals that payload's 32 bytes; the reverse source record's `bytes` field is the exact distinct 32-byte
  reverse payload and its `accepted` field equals that payload's 32 bytes;
* each read record's `index` field is its zero-based successive read position within its direction and its `bytes`
  field is a nonempty, even-length lowercase hex chunk, and, per direction, the indices are exactly `0..n-1` in
  stdout order with no gap, repeat, or reordering;
* the refusal record precedes the forward source record, so both directions are exercised after the second
  adoption was refused;
* concatenating the forward read chunks in record order yields exactly the forward source record's payload, and
  concatenating the reverse read chunks in record order yields exactly the reverse source record's payload, so
  the connection the first adoption returned still sends and receives after the refusal. The forward reads are
  the peer connection's actual reads of what the first connection wrote and the reverse reads are the first
  connection's actual reads of what the peer connection wrote, so neither direction is bound to a command
  argument or to the executable's own summary.

The fixture parses these fields structurally and binds each source record's payload and accepted count to that
direction's concatenated read result; a missing, repeated, malformed, empty or out-of-order record or field
fails the `Then`, as does a repeat adoption reported as accepted, a refusal whose single `error` field is absent
or empty, a source payload other than that direction's declared value, an accepted count
other than 32 bytes, a non-contiguous read index, a chunk that is not nonempty even-length lowercase hex, read
chunks that do not reconstruct their direction's payload, or a data record before the refusal. A failed first
adoption, or a write, read or close failure, is the scenario's `Then` failure, reported by the subject's nonzero
exit. The fixture prescribes neither a particular read chunk size nor a particular read count.

**Limits:** the executable reports the refusal the second `End.adopt` raised and the bytes the public adapters
returned on the first adoption's connections. It does not inspect the end token's descriptor, prove that the
refused adoption submitted nothing to loop A, or establish which thread a later operation ran on; those remain
implementation properties. The fixture reaches no external network, service, model, or live clock, and uses only
the local pair and the executable's staged records.

## C8 — disposing an unused opaque end leaves its adopted pair peer at end of stream

**Actor:** a downstream Lean application caller using the test-only `pipeTest` executable, which creates one
fresh local pair, adopts the left end on the selected loop as the receiving connection, leaves the right end an
opaque unadopted `Pipe.End`, disposes that unused end through `Pipe.End.dispose`, and then reads the adopted
connection through the public `Pipe.connectedStream` adapter until it reports end of stream.

**Boundary:** the supported shell contract command, which launches the executable's `c8` mode; the scenario does
not call `Pipe.pair`, `Pipe.End.adopt`, `Pipe.End.dispose`, `Pipe.connectedStream`, or any record function
itself.

**Given:** one fresh local pipe pair; the left end adopted as the receiving connection on its selected loop; the
right end left opaque and unadopted, so its descriptor is still the pair's native peer; neither end has written a
byte; and the subject's lower-level close-error control, which hands the private test-only binding the invalid
descriptor `2147483647`. No external network, service, model, or live clock.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C8`.

**Then:** the executable's complete stdout is, in printed order, exactly four records — the adoption, the
disposal, the end-of-stream summary, and the lower-level close-error control — each appearing exactly once with
its declared field shape, and these relations hold:

* the adoption record reports `name=first` with `result=ok`, so the receiving connection the reads use exists;
* the disposal record reports `name=unused` with `result=ok` and follows the adoption, so the public
  `End.dispose` of the still-unadopted end succeeded; a disposal that raised fails the scenario and is never
  treated as the expected lower-level control;
* no `pipe|read` record is present. The fixture's detector validates any such record's declared `index`/`bytes`
  shape, its decimal index and its nonempty even-length lowercase hex chunk, and it is first run against one
  fixture-local, well-formed positive-control read record that it must count exactly once; only then is the same
  detector applied to the subject's captured stdout, where it must count zero. The control lives in its own file
  and is never counted as an observed read or as an observed summary;
* exactly one end-of-stream summary appears, after the disposal; its `after` and `chunks` fields are decimal and
  are bound to the byte total and to the count of the actual `pipe|read` records, both zero, so the summary
  reports the adapter's own end-of-stream observation after the disposal rather than an empty-data read, a
  synthesized record, or an echoed expectation; and
* exactly one final `pipe|close-error` record follows the summary and reports `source=raw` with the exact decimal
  `fd=2147483647`, `result=error`, and exactly one present, nonempty `error` field. The rendered error text is
  not part of this contract: the fixture requires that the subject reported a failure with an error, not a
  particular message. This lower-level control exercises the native-to-Lean close-error mapping of the private
  test-only binding; it is never handed a pair end and is not evidence that a failed public `End.dispose`
  propagates.

The end-of-stream observation is grounded in the subject's own read path rather than in an expected token: the
driver reads through the public `Pipe.connectedStream` adapter with successive calls capped at five bytes, and its
read-until-end-of-stream helper returns only on the branch where the adapter's read answers `none`; it expects the
adopted peer to have delivered zero bytes, rejects an empty chunk or one beyond the request cap, and returns the
chunks and cumulative byte count it actually received. The driver prints those chunks first and then the
`pipe|eof|after=<decimal>|chunks=<decimal>` summary from the result it just received, so a summary cannot be
printed on a path where the adapter had not reported end of stream.

The fixture parses these fields structurally and binds the summary's counts to the actual read records. A
missing, repeated, malformed, empty or out-of-order record or field fails the `Then`, as does a disposal reported
as anything other than `ok`, a read record of any kind, a summary whose `after` or `chunks` is not the actual read
total or count, or a close-error record whose `source`, `fd` or `result` differs from its declared value or whose
`error` field is absent or empty. A read error or a failed disposal is reported by the subject's nonzero exit and
is likewise the scenario's `Then` failure. The executable reports its own indistinct-loop premise as a setup
failure and exits 2.

**Limits:** the scenario observes that the public disposal of an unused end succeeded and that the adopted peer's
public adapter then reported end of stream with no preceding data. It does not inspect the end token's descriptor,
prove which native close path the disposal took, establish when the peer's descriptor became closed, or assert
anything about a failed public `End.dispose`; the final close-error record reports only the lower-level mapping of
an invalid descriptor through the private test-only binding. The fixture reaches no external network, service,
model, or live clock, and uses only the local pair and the executable's staged records.

## C9 — disposing a spent end is harmless and leaves its adopted connection usable

**Actor:** a downstream Lean application caller using the test-only `pipeTest` executable, which creates two fresh
local pairs, adopts the first pair's `first` end on the selected loop, disposes that spent token twice through the
public `Pipe.End.dispose`, disposes the second pair's unadopted `spare` end twice, and then exchanges the fixed
forward and reverse payloads between the adopted `first` connection, its adopted peer, and the public
`Pipe.connectedStream` adapter.

**Boundary:** the supported shell contract command, which launches the executable's `c9` mode; the scenario does
not call `Pipe.pair`, `Pipe.End.adopt`, `Pipe.End.dispose`, `Pipe.connectedStream`, or any record function
itself.

**Given:** two fresh local pipe pairs; the first pair's `first` end adopted on the selected loop, and its `peer`
end adopted as the connection that exchanges bytes; the second pair's `spare` end never adopted, with that pair's
other end cleanup only and therefore absent from the record set; the fixed 32-byte forward payload
`00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef` written by the peer; and the distinct 32-byte
reverse payload `0123456789abcdeffedcba98765432100123456789abcdeffedcba9876543210` written by the adopted `first`
connection. No external network, service, model, or live clock.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C9`. The mode adopts `first`, calls public
`End.dispose first` twice, calls public `End.dispose spare` once while that token is unused and once after that
first disposal, and only then writes the forward payload through the peer connection's adapter and reads it on the
connection adopting `first` returned, and writes the reverse payload through that same adopted `first`
connection's adapter and reads it on the peer. The driver's forward binding is a write on the peer and a read on
the adopted `first`; its reverse binding is a write on the adopted `first` and a read on the peer.

**Then:** the executable's complete stdout is, in printed order, exactly these records, each appearing once with
its declared field shape:

* `pipe|adopt|name=first|result=ok`;
* `pipe|dispose|name=first|after=adopt|result=ok`;
* `pipe|dispose|name=first|after=dispose|result=ok`;
* `pipe|dispose|name=spare|after=unused|result=ok`;
* `pipe|dispose|name=spare|after=dispose|result=ok`;
* one `pipe|write|dir=forward|bytes=<hex>|accepted=<decimal>` source record;
* one or more `pipe|read|dir=forward|index=<decimal>|bytes=<hex>` records;
* one `pipe|write|dir=reverse|bytes=<hex>|accepted=<decimal>` source record; and
* one or more `pipe|read|dir=reverse|index=<decimal>|bytes=<hex>` records;

and these relations hold:

* the adoption record reports `result=ok`, so the token the disposal records name is the one `End.adopt`
  consumed;
* the two `name=first` disposal records follow the adoption in the order `after=adopt` then `after=dispose`, so
  the end already consumed by adoption was disposed, and disposed again after that prior disposal, and each
  returned; a disposal refusal fails the scenario and is reported by the subject's nonzero exit;
* the two `name=spare` disposal records follow the first pair's records with `after=unused` then `after=dispose`,
  so an end that was never adopted returned from its first disposal and its second disposal was harmless. The
  fixture asserts only that both returned; it does not assert that the first disposal closed that end's
  descriptor or that its peer observed end of stream, which C8 owns;
* the forward source record's `bytes` field is the exact 32-byte forward payload, hex-encoded, and its `accepted`
  field is the decimal `32`; the reverse source record's `bytes` field is the exact distinct 32-byte reverse
  payload, hex-encoded, and its `accepted` field is the decimal `32`;
* each read record's `index` field is its zero-based successive read position within its direction and its
  `bytes` field is a nonempty, even-length lowercase hex chunk, and, per direction, the indices are exactly
  `0..n-1` in stdout order with no gap, repeat, or reordering;
* concatenating the forward read chunks in record order yields exactly the forward source record's payload, so
  the connection produced by adopting the twice-disposed token received the peer's bytes after both disposals;
  concatenating the reverse read chunks in record order yields exactly the reverse source record's payload, so
  that same connection also sent bytes after both disposals and the peer read them; and
* the disposal records precede both source records, so both directions are exercised after every disposal and
  its repeat.

The fixture parses these fields structurally and binds each source record's payload and accepted count to that
direction's concatenated read result. A missing, repeated, malformed, empty, extra or out-of-order record or
field fails the `Then`, as does an adoption or disposal result other than `ok`, a source payload other than that
direction's declared value, an accepted count other than 32 bytes, a non-contiguous read index, a chunk that is
not nonempty even-length lowercase hex, or read chunks that do not reconstruct their direction's payload. A
failed adoption, disposal, write or read is the scenario's `Then` failure, reported by the subject's nonzero
exit. The fixture prescribes neither a particular read chunk size nor a particular read count. The executable
reports its own unpublished carrier loop as a setup failure and exits 2.

**Limits:** the scenario observes that both public disposals of a pre-adoption end token returned, including the
second after the first, and the bytes the public adapters exchanged on the connection the twice-disposed token
was adopted into. It does not inspect the token's descriptor, prove which native close path a disposal took,
prove that the disposal of the unadopted end closed its descriptor, or establish that the spare pair's peer
observed end of stream; those remain implementation properties, and the unused-end close/EOF outcome belongs to
C8. The scenario asserts nothing about the spare pair's cleanup end, which has no record. The fixture reaches no
external network, service, model, or live clock, and uses only the local pairs and the executable's staged
records.

## C10 — flushing an adopted pipe connection through its adapter succeeds

**Actor:** a downstream Lean application caller using the test-only `pipeTest` executable, which creates one
fresh local pair, adopts one end on each of two selected loops, writes through the writer end's
`Pipe.connectedStream` adapter, reads the result on the peer end through the same adapter, and then calls and
awaits that same writer adapter's `flush`.

**Boundary:** the supported shell contract command, which launches the executable's `c10` mode; the scenario does
not call `Pipe.pair`, `Pipe.End.adopt`, `Pipe.connectedStream`, `flush`, or any record function itself.

**Given:** one fresh local pipe pair; the writer end and the peer end adopted on two selected, distinct carrier
loops with distinct native contexts and owner threads; the writer end used through the public
`LeanIn.Net.Pipe.connectedStream : ConnectedStream IO.Error Runtime.Conn` adapter to write the fixed 32-byte
payload `00017c7fff8081fe0123456789abcdef00017c7fff8081fe0123456789abcdef`; and the peer end used through the same
adapter to read that payload with successive calls capped at five bytes. No external network, service, model, or
live clock.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C10`. The mode adopts both ends, writes the payload
through the writer's adapter, reads it back through the peer's adapter, calls `flush` on the writer's connection
through the same adapter dictionary, awaits it, and reads the writer connection's live-slot context again after
the call returned.

**Then:** the executable's complete stdout is, in printed order, exactly one
`pipe|adopt|name=writer|ctx=<decimal>` record, exactly one `pipe|adopt|name=peer|ctx=<decimal>` record, exactly
one `pipe|write|bytes=<hex>|accepted=<decimal>` source record, one or more
`pipe|read|index=<decimal>|bytes=<hex>` records, and exactly one final
`pipe|flush|name=writer|ctx=<decimal>|result=ok` record, each appearing once with its declared field shape, and
these relations hold:

* each adoption record's `ctx` field is one decimal native context, and the writer's context differs from the
  peer's, so the two adopted connections are reported in distinct contexts;
* the source record's `bytes` field is the exact 32-byte payload, hex-encoded, and its `accepted` field is the
  decimal `32`;
* each read record's `index` field is its zero-based successive read position and its `bytes` field is a nonempty,
  even-length lowercase hex chunk, and the indices are exactly `0..n-1` in stdout order with no gap, repeat, or
  reordering; concatenating the read chunks in record order yields exactly the source record's payload, so the
  peer adapter observed the bytes the writer adapter reported writing;
* the final flush record reports `name=writer`, a decimal `ctx` equal to the writer adoption record's `ctx`, and
  `result=ok`, so the successful flush returned on the same adopted live slot the writer's write crossed; and
* the flush record is the last record on stdout, after every read record, and no other flush record appears, so
  the success is observed after the exchange and is not restated by a later observation.

The fixture parses these fields structurally and binds the flush record's context to the writer's adoption
context, the peer's read chunks to the parsed writer payload, and the source accepted count to that payload's
bytes. A missing, repeated, malformed, empty, extra or out-of-order record or field fails the `Then`, as does a
flush reported as anything other than `ok`, a flush context other than the writer's adoption context, writer and
peer adoption contexts that are equal or non-numeric, a source payload other than the declared value, an accepted
count other than the payload's 32 bytes, a non-contiguous read index, a chunk that is not nonempty even-length
lowercase hex, or read chunks that do not reconstruct the writer's payload. A non-`ok` flush result, an adoption
failure, or a write, read or slot-lookup failure is the scenario's `Then` failure, reported by the subject's
nonzero exit. The executable reports its own indistinct-loop premise as a setup failure and exits 2. The fixture
prescribes neither a particular read chunk size nor a particular read count.

**Limits:** the scenario observes that the public adapter's `flush` returned successfully on the connection the
writer's adoption produced, and that this connection still named the writer's adopted live slot afterwards. It
does not claim that flush drains, blocks on, or guarantees delivery of pending bytes: the peer reads the payload
before `flush` is called, so that exchange identifies the route rather than acting as a flush barrier. The record
set binds the flush to the adopted writer slot instead of a separately constructed connection; which adapter
supplied the read, write and flush dictionaries is a property of the executable's own source, not something the
record labels alone establish. The fixture reaches no external network, service, model, or live clock, and uses
only the local pair and the executable's staged records.

## C11 — a pending accepted adoption is settled with an error before the context-free call returns

**Actor:** a runtime client that owns a `CarrierLoop` context on its own calling thread, has a pending accepted
`Pipe.End.adopt` on that loop, and calls the public `LeanIn.Runtime.npUvCtxFree` on the loop's native handle
while that adoption is pending.

**Boundary:** the supported shell contract command, which launches the executable's `c11` mode; the scenario
does not create the loop, adopt the end, call the free API, or emit a record itself. The subject's single `When`
is the public context-free call; its `Then` reads what that call returned and the state of that same adoption
task at its return.

**Given:** one fresh carrier loop that the owning client creates, bootstraps and registers on its own thread,
with no driver thread ever servicing it; one fresh local pipe pair from `Pipe.pair`; and the pair's left end
submitted as `Pipe.End.adopt` on that loop, with the client driving the public adoption's step only to the point
where the queued adoption is parked on the task's own cell. The same calling thread then completes one second
public `LeanIn.Runtime.runFresh` call whose root finishes immediately, leaving the original loop still live with
its adoption still pending. The client's step context is `Task.Ctx.unbound` with a push that fires the delivered
continuation inline on the resolving thread. No network, live clock, filesystem, model, or mock is used.

**When:** the caller runs `nix develop -c bash tests/pipe.sh C11`; after that setup, the mode's contract action is
one public `LeanIn.Runtime.npUvCtxFree` call on the original loop's handle, without awaiting the adoption task.

**Then:** the executable's complete stdout is, in printed order, exactly two records, each appearing once with
its declared field shape:

* `pipe|adopt|ctx=<decimal>|after=free|state=settled|result=error` — the adoption task's own continuation
  recorded an `IO.Error` settlement during the free call — or `pipe|adopt|ctx=<decimal>|after=free|state=pending`
  if it recorded none; followed by
* `pipe|free|ctx=<decimal>|result=<decimal>` — the free call's own result.

and these relations hold:

* the adoption record precedes the free-return marker, so a settlement cannot be attributed to a later
  observation, poll, or watchdog expiry;
* both records name the same decimal native context handle, binding the adoption that settled to the loop the
  free call was made on;
* the free-return record reports `result=1`, the documented complete-teardown result for a successful release;
* the adoption record reports `state=settled` and `result=error`, from the outcome that same accepted adoption
  task's own continuation recorded during the free call, so the task was settled with an `IO.Error` before the
  free call returned; a pending task fails this `Then` and is never treated as a timeout or a pass; and
* no extra, repeated, blank or out-of-order record or required field appears. The rendered error text is not
  part of this contract: only that the settlement's outcome was an error.

The executable's own setup premise — the adoption's continuation had already run before the free call — is a
setup failure and exits 2, so the `Then` never treats a refused submission as an unsettled task. The fixture
prescribes no error message, no timing, and no native event count.

**Limits:** the scenario observes that this one accepted, queued adoption on this client-owned loop was settled
with an error before the public free call returned `1`, and that both records name the same native context. The
second `Runtime.runFresh` call is prior public setup on the same owner thread, with its own immediate no-op root;
the scenario makes no assertion about registry internals or lookups, about which native teardown branch runs, or
about how the release path is chosen. It observes only that the original loop's accepted adoption settled at the
free-call boundary. The setup drives the public async value's step directly with `Task.Ctx.unbound` and fires its
delivered continuation
inline through `Task.Item.fire`; that is the test-only inline continuation path, not the executor's normal
timing, and it is what makes the parked task's settlement observable without inspecting the join cell or
polling. The fixture creates its loop with `CarrierLoop.new`, so that loop's owner is bound; `Task.Ctx.unbound`
is only the test delivery context, and it is that context whose push fires `Task.Item.fire` inline. The fixture
therefore does not hold `l.owner` during this inline delivery. Production `resumeShared` enqueues rather than
running the continuation inline, and the bound-owner free branch releases `l.owner` before `CarrierLoop.stop`
and the settlement that follows it. A separate free on a still-unbound loop instead holds the owner mutex
across the settlement and the native release; an inline continuation on that branch that re-entered
`npUvCtxFree` for the same unbound loop could deadlock on that mutex. C11 makes no executor-timing or
reentrant-free claim and does not test the still-unbound-loop branch. The scenario does not assert which native
teardown branch ran, does not claim that every free path settles every waiter, makes no claim about the error
message, and does not test an off-owner or refused free. The fixture reaches no external network, service,
model, or live clock.

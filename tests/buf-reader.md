# Buffered-reader contract

The subject is `LeanIn.Net.BufReader`, a reader over `LeanIn.Net.ConnectedStream ε α`. A read of `n` bytes
issues underlying reads until `n` bytes have arrived or the stream reports end of stream; bytes the stream
delivered past the caller's request are retained for the next read. `none` means end of stream with no bytes
left to return, including no retained suffix; a read that reaches end of stream after collecting bytes returns
those bytes rather than reporting `none`.

The cancelable read is `read?`: when the carrier offers `ConnectedStream.recv?`, the retained suffix serves the
request first and each refill is one bounded wait through the field carrying the caller's hooks, clock, stop and
deadline, with bytes collected for an interrupted or failed request restored to the suffix; when the field is
`none`, the request is served through plain `read` regardless of any supplied stop or deadline, which are
observed only when that plain read completes.

The test-only `bufReaderTest` executable is the downstream consumer these scenarios drive. Its `short-read`,
`retain` and `eof` modes each print one structured stdout `bufReaderTest|<mode>|field=value` record naming the
scripted source, every request, every returned value (with `eof` for end of stream), the returned sizes and EOF
flags, and the underlying read count. Its `field-read`, `field-stop` and `field-deadline` modes over the
field-offering fake, its `fallback` mode over the stub `none` dictionary, and its `pipe-assemble` and `pipe-stop`
modes over a real adopted pipe end print the same structured record shape with the cancelable-read outcome,
suffix and per-call observation fields named below. `tests/buf-reader.sh` parses the named fields and owns the
assertions.

On a fresh checkout, build the test executable before running any scenario:

```
nix develop -c lake build bufReaderTest
```

Run one scenario from the repository root with `nix develop -c bash tests/buf-reader.sh BR1` (likewise `BR2`,
`BR3`, `BR4`, `BR5`, `BR6`; several scenario ids may be passed in one invocation). The script's exit status
classifies the run:

| status | classification |
| --- | --- |
| `0` | the scenario passed |
| `1` | the scenario's own `Then` failed: a parsed field does not stand in the required relation |
| `2` | setup failed: the build executable is missing, the driver exited nonzero, or stdout did not carry exactly one well-formed subject record with every required nonempty field |
| `124` | the subject outlived the bounded invocation: the subject watchdog expired |
| `137` | the subject was terminated by `SIGKILL` |

`124` and `137` are neither a `Then` failure nor a setup failure: no record was produced to assert against, and
the fixture reports the expiry on stderr as `buf-reader: WATCHDOG EXPIRED` (SIGKILL as `buf-reader:
TERMINATED`). The invocation is bounded by `LEANIN_WATCHDOG` seconds (default `60`). GNU `timeout`'s own
statuses `125`-`127` are setup failures.

## The fixture

BR1–BR3 run against a fresh, deterministic, in-process fake `ConnectedStream IO.Error Fake`, and BR5 drives the
same fake through the stub dictionary whose `recv?` field is `none`. The fake holds only ordered scripted source
chunks and a per-read cap; it returns at most the cap from the next chunk, returns `none` when its chunks are
depleted, and records how many reads it answered and whether any returned fewer bytes than were asked for. It
never retains bytes past a request, so retention observed through the reader is the reader's own. BR4 extends
the fake with a scripted cancelable `recv?` field that records the hooks, clock, stop and deadline handed to
each call; BR6 drives one reader over real adopted `Pipe` socketpair ends with the harness clock as the only
timing source. No scenario reaches the network, a language model or a live clock.

## BR1 — requested bytes are assembled from short underlying reads

**Actor:** a downstream application caller requesting ten bytes from the reader.

**Boundary:** `nix develop -c bash tests/buf-reader.sh BR1`, which runs `bufReaderTest short-read`; the scenario
does not call reader internals.

**Given:** a fresh fake with scripted source `abcdefghij` and a three-byte read cap, and a caller request of ten
bytes.

**When:** the caller runs the shell contract command.

**Then:** the single `bufReaderTest|short-read|...` record has `source=abcdefghij`, `request=10`, `read` equal
to the first `request` bytes of that parsed source, `readSize=10`, `eof=no` and `underlyingShort=yes`. The
fixture derives the expected bytes from the parsed source and request rather than retyping them, so a read that
dropped bytes across the four short reads, or an incomplete result while source bytes remained available, fails
the comparison.

**Why:** a short carrier result must not make the reader drop bytes or report an incomplete result while the
requested source bytes are available.

## BR2 — over-delivered bytes are the next read's exact suffix

**Actor:** a downstream application caller making two successive reads.

**Boundary:** `nix develop -c bash tests/buf-reader.sh BR2`, which runs `bufReaderTest retain`.

**Given:** a fresh fake with scripted source `abcdefgh` and an eight-byte read cap, and two caller requests of
four bytes; the one scripted chunk is delivered in response to the first underlying read and is then depleted.

**When:** the caller runs the shell contract command.

**Then:** the single `bufReaderTest|retain|...` record has `source=abcdefgh`, `firstRequest=4` and
`secondRequest=4`, `first` equal to the first `firstRequest` bytes of the parsed source (`abcd`), `second` equal
to the next `secondRequest` bytes beginning at `firstRequest` (`efgh`), `firstReadSize=4` and
`secondReadSize=4`, `firstEof=no` and `secondEof=no`, `firstUnderlying=1` and `secondUnderlying=0`. The fixture
derives both expected slices from the parsed source and request fields and reads every count from that same
record, so finding `abcd` and `efgh` in the output is not sufficient: the second result must be the retained
suffix, returned with no further carrier read.

**Why:** read-ahead must preserve the unreturned suffix for the next public read rather than discard or
re-fetch it.

## BR3 — retained bytes are returned before EOF

**Actor:** a downstream application caller making successive reads until the stream ends.

**Boundary:** `nix develop -c bash tests/buf-reader.sh BR3`, which runs `bufReaderTest eof`.

**Given:** a fresh fake with scripted source `abcdef` and a six-byte read cap, and three caller requests of four
bytes; the fake returns the full source once and reports `none` thereafter.

**When:** the caller runs the shell contract command.

**Then:** the single `bufReaderTest|eof|...` record has `source=abcdef` and each request field equal to `4`;
`first` equals the first four source bytes (`abcd`) with `firstEof=no`; `second` equals the source suffix after
the first request (`ef`), which is shorter than the second request, with `secondEof=no`; and `third` is `eof`
with `thirdEof=yes`. The source slices, request fields, returned fields and EOF flags are all read from their
named fields in that same record, so EOF surfaced before the retained `ef` was returned, or a data-shaped third
result after the source was exhausted, fails.

**Why:** end of stream must not overtake bytes already delivered to the reader but not yet returned to its
caller.

## BR4 — the field-offering carrier's cancelable outcomes pass through the reader

**Actor:** a downstream application caller issuing cancelable reads from the reader over a carrier that offers
`ConnectedStream.recv?`.

**Boundary:** `nix develop -c bash tests/buf-reader.sh BR4`, which runs `bufReaderTest field-read`, `field-stop`
and `field-deadline`; the scenario does not call reader internals.

**Given:** the field-offering fake scripts `abcdefgh` delivered as `abc` then `defgh`, supplies the caller's
hooks marker `4242`, clock marker `4241`, stop and deadlines `1000` and `2000`; `field-stop` resolves the stop
before the second request; `field-deadline` scripts the fake's expiry `bufReaderTest fake: deadline expired` as
the second field outcome.

**When:** the caller runs the shell contract command.

**Then:** each mode prints one structured record. In `field-read`, the two refills carry the caller's exact
hooks, clock, stop id and first deadline (bound to the record's `hooksMarker`, `clockNow`, `stopId` and
`deadline1` values), the first request returns the source prefix, and the second request is served from the
retained suffix (`efgh`) with no further field call (`underlyingAfterSecond` equal to `underlyingAfterFirst`).
In `field-stop`, the resolved stop wins (`secondOutcome=stop` with no bytes returned), the bytes already taken
for the interrupted request are restored, and `thirdOutcome=data|thirdRead=ef` binds that the next read serves
the retained suffix without another field call. In `field-deadline`, `secondOutcome=error|secondDetail=bufReaderTest fake: deadline expired`
binds the propagated expiry on the carrier's `IO.Error` channel, the collected suffix is restored, and the
subsequent read serves `ef`. Suffix retention is unchanged throughout.

**Why:** a reader over a field-offering carrier must pass the caller's cancellation context to every refill,
preserve the stop/deadline outcome shapes, and not consume or drop bytes already taken for an interrupted or
failed request.

## BR5 — a field-none carrier serves plain reads regardless of stop or deadline

**Actor:** a downstream application caller issuing a cancelable read from the reader over a carrier whose
`ConnectedStream.recv?` is `none`.

**Boundary:** `nix develop -c bash tests/buf-reader.sh BR5`, which runs `bufReaderTest fallback` over the
fixture's stub `none` dictionary.

**Given:** a fresh stub fake with `recv?` at its `none` default, scripted source `abcdefgh` behind a three-byte
per-read cap, a resolved stop and a `1000` deadline supplied to the first read, then a four-byte second read.

**When:** the caller runs the shell contract command.

**Then:** the single `bufReaderTest|fallback|...` record has `recvField=none`, `stopResolved=yes`,
`deadline=1000`, `request1=10`, `firstOutcome=data`, `firstRead` equal to the parsed source prefix served
through plain `read`, `firstReadSize` equal to the returned length, `firstEof=no`, a positive
`underlyingAfterFirst`, and `fieldAfterFirst=0`; the second request reports `secondOutcome=eof` with
`fieldAfterSecond=0`. The fixture derives the expected bytes from the parsed source and request and requires
both field-call counts to be zero, so falling back to plain `read` while consulting the absent field, refusing
on the supplied stop or deadline, or masking the stop/deadline as outcomes fails.

**Fallback rule:** when the carrier offers the field, each refill is a bounded wait through the field carrying
the caller's hooks, clock, stop and deadline. On a field-`none` carrier plain `read` serves the request
regardless of any supplied stop or deadline — there is no refusal branch — and such a stop or deadline is not
observed until the underlying plain read completes.

**Why:** the reader composes with carriers that cannot cancel reads by serving their requests normally rather
than refusing them, and the promise its contract states must match that behavior.

## BR6 — one reader over a real pipe end assembles through the field and retains bytes across a stop

**Actor:** a downstream application caller issuing cancelable reads from one reader over a real adopted pipe-end
carrier.

**Boundary:** `nix develop -c bash tests/buf-reader.sh BR6`, which runs `bufReaderTest pipe-assemble` and
`pipe-stop` against the public `Pipe.connectedStream` over a real `Runtime.Conn` end with the harness clock.

**Given:** in `pipe-assemble`, the peer end writes `abc`, then writes `def` after the harness clock reaches the
scheduled virtual instant, and the caller requests six bytes with `deadline=none`; in `pipe-stop`, the peer end
writes `abcdef`, the first four-byte read leaves the `ef` suffix, the second read supplies a resolved stop and a
`1000` deadline and the harness clock then advances past the armed deadline.

**When:** the caller runs the shell contract command.

**Then:** the `bufReaderTest|pipe-assemble|...` record has `source=abcdef`, `request=6`, `outcome=data`,
`read` equal to the parsed source prefix `abcdef`, `readSize=6`, `eof=no`, `deadline=none` and a positive
`secondWriteDelay`, binding that the request was assembled across the peer's two writes through the field. The
`bufReaderTest|pipe-stop|...` record has `firstOutcome=data` with the four-byte prefix `abcd`, the stop winner
`secondOutcome=stop` with no bytes returned, `deadline2=1000` and `advance=yes` binding the real-carrier
advance-withdraw choreography, and `thirdOutcome=data|thirdRead=ef` binding that the retained suffix is served
on the next call.

**Limit:** `pipe-assemble` runs with `deadline=none` on the real carrier; a real deadline leg on the
virtual-advance clock would race the advance, so deadline passthrough on a real carrier is covered instead by
`pipe-stop`'s real advance-withdraw choreography and the fake modes' `field-deadline` passthrough.

**Why:** the same reader must work end to end over the real carrier dictionary that offers the cancelable
field, assembling short deliveries and preserving bytes across a stop without losing them.

## What these scenarios do and do not show

They can **falsify** the named relations on the record the executable prints: a dropped byte, a discarded or
re-fetched suffix, or EOF overtaking retained bytes fails its comparison. They cannot **establish adequacy** —
that the reader has no other behavior — and no number of passing runs gets there. The fake supplies scripted
input only and does not model a carrier that violates the bounded-read or end-of-stream contract, so the
reader's described behavior for such a carrier is not exercised here.

The cancelable scenarios carry their own stated limits: `pipe-assemble` pins `deadline=none` on the real pipe
carrier, with deadline passthrough covered by `pipe-stop`'s real advance-withdraw choreography and the fake
modes' `field-deadline` passthrough. The fake field modes model scripted field outcomes only; they do not
model a carrier that violates the bounded-read or cancellation contract.

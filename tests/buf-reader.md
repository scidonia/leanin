# Buffered-reader contract

The subject is `LeanIn.Net.BufReader`, a reader over `LeanIn.Net.ConnectedStream ε α`. A read of `n` bytes
issues underlying reads until `n` bytes have arrived or the stream reports end of stream; bytes the stream
delivered past the caller's request are retained for the next read. `none` means end of stream with no bytes
left to return, including no retained suffix; a read that reaches end of stream after collecting bytes returns
those bytes rather than reporting `none`.

The test-only `bufReaderTest` executable is the downstream consumer these scenarios drive. Its `short-read`,
`retain` and `eof` modes each print one structured stdout `bufReaderTest|<mode>|field=value` record naming the
scripted source, every request, every returned value (with `eof` for end of stream), the returned sizes and EOF
flags, and the underlying read count. `tests/buf-reader.sh` parses the named fields and owns the assertions.

On a fresh checkout, build the test executable before running any scenario:

```
nix develop -c lake build bufReaderTest
```

Run one scenario from the repository root with `nix develop -c bash tests/buf-reader.sh BR1` (likewise `BR2`,
`BR3`). The script's exit status classifies the run:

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

Every scenario runs against a fresh, deterministic, in-process fake `ConnectedStream IO.Error Fake`. The fake
holds only ordered scripted source chunks and a per-read cap; it returns at most the cap from the next chunk,
returns `none` when its chunks are depleted, and records how many reads it answered and whether any returned
fewer bytes than were asked for. It never retains bytes past a request, so retention observed through the
reader is the reader's own. No scenario reaches the network, a language model or a live clock.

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

## What these scenarios do and do not show

They can **falsify** the named relations on the record the executable prints: a dropped byte, a discarded or
re-fetched suffix, or EOF overtaking retained bytes fails its comparison. They cannot **establish adequacy** —
that the reader has no other behavior — and no number of passing runs gets there. The fake supplies scripted
input only and does not model a carrier that violates the bounded-read or end-of-stream contract, so the
reader's described behavior for such a carrier is not exercised here.

# Delimiter-delimited buffered-reader contract

The subject is `LeanIn.Net.BufReader.recvUntil` and its cancelable form `BufReader.recvUntil?`: a read that
scans until a delimiter appears, returns the consumed slice **including** the delimiter, retains bytes
delivered past the hit exactly as `read` does, reports a typed `capped` outcome with every scanned byte
restored ahead of the retained suffix, and finds a delimiter whose bytes straddle fill boundaries across as
many fills as needed. The typed outcome `LeanIn.Net.RecvUntilResult` has three constructors: `found` (bytes
ending with the delimiter, at most `maxLen`), `capped` (the cap was reached with no delimiter; scanned bytes
restored), and `eof` (end of stream before the delimiter; collected bytes returned). The cancelable form keeps
`read?`'s outcome shape: outer `none` is the caller's stop with scanned bytes restored, `some none` is end of
stream with nothing collected, and `some (some r)` carries the result.

The test-only `bufReaderTest` executable is the downstream consumer these scenarios drive. Its
`until-straddle`, `until-cap`, `until-suffix`, `until-stop`, `readline-strip`, `field-until` and
`field-none` modes each print one structured stdout `bufReaderTest|<mode>|field=value` record.
`until-straddle` names the scripted source, delimiter, `found` outcome, returned bytes and size, the
underlying read count and short-read flag, and every underlying delivery. `until-cap` binds both legs —
the capped first call and the bigger-cap retry — with their outcomes, returned bytes and sizes, and
underlying read counts. `until-suffix` binds the delimiter hit and the follow-up plain read with its
size, EOF flag, and underlying read counts. `until-stop` binds the stop leg's outcome, field-call and
plain-read counts and per-call hook/clock/stop/stop-resolved observations, then the plain continuation
leg's outcome, bytes, size, field-call and plain-read counts. `readline-strip` binds three line legs and
a plain suffix read, with each line's bytes rendered escaped (`\n`, `\r`, backslash doubled, other
non-printables as `\xNN`) so the record stays on one line; the fixture compares that escaped literal
form. `field-until` binds the connected-stream record's `recvUntil?` field match (`some`) and four
direct field legs with outcomes, returned bytes and sizes, carrier-side suffix contents and sizes, chunk
deliveries, and per-call hook/clock/stop/stop-resolved/deadline observations. `field-none` binds the
stub record's `recvUntil?` match (`none`), the refusal marker, the supplied caller context, and the
read/field/chunk counts.
`tests/bufreader-recvuntil-contract.sh` parses the named fields and owns the assertions.

On a fresh checkout, build the test executable before running any scenario:

```
nix develop -c lake build bufReaderTest
```

Run one scenario from the repository root with `nix develop -c bash tests/bufreader-recvuntil-contract.sh RU1`
(likewise `RU2`, `RU3`, `RU4`, `RU5`, `RU6`; several scenario ids may be passed in one invocation). The
script's exit status classifies the run:

| status | classification |
| --- | --- |
| `0` | the scenario passed |
| `1` | the scenario's own `Then` failed: a parsed field does not stand in the required relation |
| `2` | setup failed: the build executable is missing, the driver exited nonzero, or stdout did not carry exactly one well-formed subject record with every required nonempty field |
| `124` | the subject outlived the bounded invocation: the subject watchdog expired |
| `137` | the subject was terminated by `SIGKILL` |

`124` and `137` are neither a `Then` failure nor a setup failure: no record was produced to assert against,
and the fixture reports the expiry on stderr as `recv-until-contract: WATCHDOG EXPIRED` (SIGKILL as
`recv-until-contract: TERMINATED`). The invocation is bounded by `LEANIN_WATCHDOG` seconds (default `60`).
GNU `timeout`'s own statuses `125`-`127` are setup failures.

## The fixture

RU1–RU4 run against the same deterministic, in-process fake `ConnectedStream IO.Error Fake` that the existing
buffered-reader contract uses. The fake holds only ordered scripted source chunks and a per-read cap; it
returns at most the cap from the next chunk, returns `none` when its chunks are depleted, and records how many
reads it answered, whether any returned fewer bytes than were asked for, and the bytes each read delivered.
It never retains bytes past a request, so retention observed through the reader is the reader's own. RU5
extends the fake with a scripted cancelable `recv?` field and the `dataThenStop` step, which serves its bytes
and resolves the caller's stop cell so the next field call observes the resolved stop; the field records the
hooks, clock, stop id, stop-resolved state and deadline handed to each call. RU6 drives two dictionaries over
the fake: a wired one whose `recvUntil?` field scans scripted chunks with its own carrier-side suffix cell
over the library's public `findDelimiter` and records each call's hooks, clock, stop id, stop-resolved state
and deadline, and a stub dictionary whose `recvUntil?` is its `none` default while plain `read` serves its
scripted chunk. No scenario reaches the network, a language model or a live clock.

## RU1 — a delimiter straddling fill boundaries is found, with its bytes in separate deliveries

**Actor:** a downstream application caller requesting the bytes up to and including a delimiter whose bytes
cannot arrive in one underlying read.

**Boundary:** `nix develop -c bash tests/bufreader-recvuntil-contract.sh RU1`, which runs
`bufReaderTest until-straddle`; the scenario does not call reader internals.

**Given:** a fresh fake with scripted source `abcde` and a two-byte per-read cap, so the source is delivered
as `ab`, `cd`, `e` across three underlying reads; no `recv?` field; a plain `recvUntil` with delimiter `cde`
and `maxLen` 10.

**When:** the caller runs the shell contract command.

**Then:** the single `bufReaderTest|until-straddle|...` record has `source=abcde`, `delimiter=cde`,
`outcome=found`; `read` equals the whole parsed source, ends with the `delimiter` value, and has
`readSize` equal to its own length and equal to `5`; `underlyingReads` is at least two and
`underlyingShort=yes`; and the record's per-delivery fields (`delivery1`, `delivery2`, ..., whatever count
the record carries, numbered contiguously from 1) concatenate to the parsed source, with the delimiter value
not contained in any single delivery. A result that drops or reorders a straddled byte, returns before the
delimiter completed, or finds the whole needle inside one delivery fails the comparison.

**Why:** a delimiter whose bytes straddle fill boundaries must be found across as many fills as needed; the
bounded-tail rescan choice is pinned here observably.

## RU2 — cap-exceeded is a typed visible outcome, the suffix survives, and a bigger-cap retry continues

**Actor:** a downstream application caller scanning for a delimiter under a cap too small to reach it, then
retrying with a bigger cap.

**Boundary:** `nix develop -c bash tests/bufreader-recvuntil-contract.sh RU2`, which runs
`bufReaderTest until-cap`; the scenario does not call reader internals.

**Given:** a fresh fake with scripted source `abcde` and a 4096-byte per-read cap, so one underlying read
stages the whole source; delimiter `de`; two plain `recvUntil` legs in one mode — `maxLen` 3 first (the
needle ends at index 5, beyond the cap), then `maxLen` 10.

**When:** the caller runs the shell contract command.

**Then:** the single `bufReaderTest|until-cap|...` record has `source=abcde`, `delimiter=de`, `maxLen1=3`,
`firstOutcome=capped` (never `found`, never `eof`, never an empty or data-shaped read),
`underlyingAfterFirst` at least one, `maxLen2=10`, `secondOutcome=found`; `secondRead` equals the full parsed
source and ends with the `delimiter` value; `secondReadSize` equals the length of `secondRead` and equals `5`;
and `underlyingAfterSecond` equals `underlyingAfterFirst`, so the retry consumed zero new carrier reads and
everything came from the restored bytes. A cap that looks like end of stream, silently drops the scanned
bytes, loses the suffix, or forces the retry to re-read the carrier fails.

**Why:** the cap must be visible and typed, the suffix cell must survive a cap-exceeded call intact, and a
retry with a bigger cap must continue correctly — restore-on-cap semantics bound end to end.

## RU3 — over-delivered bytes after a hit are the next read's exact suffix

**Actor:** a downstream application caller reading to a delimiter mid-chunk, then reading the remainder
normally.

**Boundary:** `nix develop -c bash tests/bufreader-recvuntil-contract.sh RU3`, which runs
`bufReaderTest until-suffix`; the scenario does not call reader internals.

**Given:** a fresh fake with scripted source `abcXdef` and a 4096-byte per-read cap, one underlying read
delivering the whole source; delimiter `X`, `maxLen` 10; then a plain `read 3`.

**When:** the caller runs the shell contract command.

**Then:** the single `bufReaderTest|until-suffix|...` record has `source=abcXdef`, `delimiter=X`,
`outcome=found`; `read` equals the parsed source prefix through the delimiter (`abcX`) and ends with the
`delimiter` value; `readSize` equals the length of `read` and equals `4`; `underlyingAfterFirst` is at least
one; `nextRequest=3`; `nextRead` equals the source suffix after the delimiter (`def`); `nextEof=no`; and
`nextUnderlying=0` with `underlyingAfterNext` equal to `underlyingAfterFirst`, so the follow-up read was
served from the retained suffix with no further carrier read. Suffix bytes dropped, re-fetched, or served out
of order fail.

**Why:** a hit must retain the over-delivered bytes exactly as `read` does — the suffix-retention outcome the
delimiter path requires.

## RU4 — `\r\n` is stripped, every bare `\r` survives

**Actor:** a downstream application caller reading lines from a stream whose line endings mix `\r\n`,
bare mid-line `\r`, and a final line terminated by end of stream.

**Boundary:** `nix develop -c bash tests/bufreader-recvuntil-contract.sh RU4`, which runs
`bufReaderTest readline-strip`; the scenario does not call reader internals.

**Given:** a fresh fake with scripted source `alpha\r\nXYZbe\rta\nlast\r` and a 4096-byte per-read cap,
so one underlying read delivers the whole source; four plain legs in one mode — `readLine 32`, a plain
`read 3`, then two more `readLine 32` calls. The record renders byte values with control bytes escaped
(`\n`, `\r`, backslash doubled, other non-printables as `\xNN`), so a line's bytes stay on the record's
one line; the escaped sequences are literal text in the record and the fixture compares that literal
form.

**When:** the caller runs the shell contract command.

**Then:** the single `bufReaderTest|readline-strip|...` record has `source=alpha\r\nXYZbe\rta\nlast\r`
(escaped form) and `maxLen=32`. Leg 1 — `line1Outcome=found`; `line1Read` equals the source prefix before
the first escaped `\r\n` (`alpha`): the `\r\n` pair is stripped, binding the delimiter-inclusive hit and
the stripping rule in one relation; `line1ReadSize` equals the length of `line1Read` (`5`);
`line1Underlying` at least one. Suffix leg — `nextRequest=3`; `nextRead` equals the three source bytes
following that first `\r\n` (`XYZ`); `nextEof=no`; `nextUnderlying=0`, the follow-up read served from the
retained suffix. Leg 2 — `line2Outcome=found`; `line2Read` equals the source span between that suffix and
the next `\n` with the line break stripped (`be\rta`): the bare mid-line `\r` is **preserved** — a
stripped value (`beta`) fails; `line2ReadSize` equals the length of `line2Read` (`5`);
`line2Underlying=0`, this line too served from the suffix with no carrier read. Leg 3 — `line3Outcome=eof`;
`line3Read` equals the source tail (`last\r`) **as-is**: the trailing bare `\r` is not stripped at end of
stream — the same equality that pins the mid-line case pins this one; `line3ReadSize` equals the length of
`line3Read` (`5`); `line3Underlying` at least one (the end-of-stream refill). A `\r` stripped anywhere the
rule forbids, a `\n` left in a `found` payload, a line leg that masquerades a cap as a line, or a suffix
re-fetch fails the comparison.

**Limit:** the `\r\r\n`-leaves-one-`\r` refinement of the stripping rule is stated by the design but is not
scenario-pinned here — the staged source exercises the required cases (`\r\n` stripped, bare `\r` preserved
mid-line and at end of stream). `readLine?`'s cancelable mechanics are not separately staged: it shares
`recvUntil?`'s stop/race machinery (pinned by RU5) and the same strip helper; its outer-shape passthrough
is inspected. The mode exercises the plain `readLine` legs.

**Why:** the stripping rule is pinned with the bare-`\r`-not-stripped case; the mode stages all three
shapes — `\r\n` stripped, bare mid-line `\r` preserved, trailing bare `\r` preserved at end of stream —
against one deterministic source, with the suffix-served relations carried through the line path.

## RU5 — a resolved stop mid-scan yields outer none with the scanned bytes restored for continuation

**Actor:** a downstream application caller issuing a cancelable delimiter scan whose stop resolves after the
first delivery.

**Boundary:** `nix develop -c bash tests/bufreader-recvuntil-contract.sh RU5`, which runs
`bufReaderTest until-stop`; the scenario does not call reader internals.

**Given:** the field-offering fake with the scripted step `dataThenStop`: the first field call delivers its
bytes and resolves the caller's stop cell, so the next field call observes the resolved stop and reports
outer `none`. Script: plain-read source `cdef`, field script `[dataThenStop "ab"]`; caller supplies hooks
marker `4242`, clock marker `4241`, deadline `1000`, delimiter `de`, `maxLen` 10; then a plain
`recvUntil "de" 10` continuation leg in the same mode.

**When:** the caller runs the shell contract command.

**Then:** the single `bufReaderTest|until-stop|...` record has `source=abcdef`, `delimiter=de`;
`firstOutcome=stop` (outer `none`, never `eof` or a data shape); `firstFieldCalls=2` and
`firstPlainReads=0`, so the race was observed by the field, not by a plain read; `call1StopResolved=no` (the
first call delivered data) and `call2StopResolved=yes` (the second call observed the resolved stop), with
both calls carrying the record's `stopId`, `hooksMarker=4242` and `clockNow=4241`; then `secondOutcome=found`;
`secondRead` equals the source prefix through the delimiter (`abcde`) — the `ab` scanned before the stop was
restored and the plain-read refill completes the span to the needle's end — and ends with the `delimiter`
value; `secondReadSize` equals the length of `secondRead` and equals `5`; the source byte after the delimiter
(`f`) is not part of the result and stays retained in the reader's suffix (retention after a hit is pinned by
RU3; this record's printed fields do not carry it); and `secondFieldCalls` equals `firstFieldCalls` (no
further field calls) with `secondPlainReads` at least one (the continuation used the plain path). A stop that
returns bytes, drops the scanned `ab`, or forces the continuation to lose order fails.

**Why:** the stop-race arm of `recvUntil?` must preserve the three-outcome shape, consume nothing on a stop
winner, and restore the scanned bytes so the next call continues correctly — the `read?` pair's semantics
carried to the delimiter scan.

## RU6 — a wired carrier's field passes outcomes through; an unwired carrier's `none` stays an honest refusal

**Actor:** a downstream application caller asking the connected-stream record itself for the
delimiter-delimited read — first on a carrier that offers the field, then on one that does not.

**Boundary:** `nix develop -c bash tests/bufreader-recvuntil-contract.sh RU6`, which runs
`bufReaderTest field-until` and `bufReaderTest field-none` in one invocation; the scenario does not call
carrier internals.

**Given:** two dictionaries over the same in-process fake. The wired dictionary offers `recvUntil?` over
scripted chunks `abcXdef`, `ghij`, `klmn`, with the fake's own suffix cell for retention and cap
restoration and each call recorded with hooks, clock, stop id, stop-resolved state and deadline. The stub
dictionary leaves `recvUntil?` at its `none` default while plain `read` still serves its scripted chunk
`abcdef`. Caller supplies hooks marker `4242`, clock marker `4241`, a fresh stop, and deadlines
`1000`/`2000`/`3000`/`4000` across the four wired legs.

**When:** the caller runs the shell contract command.

**Then:** the `bufReaderTest|field-until|...` record has `recvUntilField=some` and: leg 1 —
`delimiter1=X`, `maxLen1=10`, `firstOutcome=found`, `firstRead=abcX`, `firstReadSize` equals the length of
`firstRead` (`4`), `firstSuffix=def`, `firstSuffixSize=3`, `firstChunkDeliveries=1` (the over-delivered
bytes are retained in the **carrier's own** suffix cell); leg 2 — `delimiter2=f`, `maxLen2=10`,
`secondOutcome=found`, `secondRead=def`, `secondReadSize=3`, `secondSuffixSize=0`,
`secondChunkDeliveries=0` (the follow-up was served from that retained carrier-side suffix with no new
chunk delivery); leg 3 — `delimiter3=Z`, `maxLen3=3`, `thirdOutcome=capped`,
`thirdReadSize=0`, `thirdSuffix=ghij`, `thirdSuffixSize=4`, `thirdChunkDeliveries=1` (the cap restored
every scanned byte intact into the carrier's suffix cell); leg 4 — `delimiter4=Z`, `maxLen4=20`,
`fourthOutcome=eof`, `fourthRead=ghijklmn`, `fourthReadSize` equals the length of `fourthRead` (`8`),
`fourthSuffixSize=0`, `fourthChunkDeliveries=1` (the continuation consumed the restored suffix and one
further chunk into end of stream). Across the legs: `fieldCalls=4`; every per-call observation binds the
caller's context — `call{i}Hooks=4242`, `call{i}Clock=4241`, `call{i}Stop` equal to the record's `stopId`,
`call{i}StopResolved=no`, and `call{i}Deadline` equal to `1000`, `2000`, `3000`, `4000` respectively. An
outcome reshaped in passthrough, a cap that drops or reorders the carrier-buffered bytes, a retention that
lands anywhere but the carrier's suffix, or a call that loses the caller's hooks/clock/stop/deadline fails.

The `bufReaderTest|field-none|...` record has `recvUntilField=none` and `fieldRoute=refused` — the caller
asked the record for the field, got `none`, and refused without substituting an unsized read — with
`underlyingReads=0`, `fieldCalls=0`, `chunkDeliveries=0` (the refusal consumed nothing: no plain read, no
field call, no chunk delivery) and the supplied `stopId`, `hooksMarker=4242`, `clockNow=4241` and
`deadline=1000` recorded. In the same run, the record-boundary match that returns `none` here returns
`some` in `field-until`'s record (`recvUntilField=some`), so the detector that finds the refusal is shown
finding the wired field in the same invocation.

**Limit:** the wired fake is driver-authored scan code over the library's public `findDelimiter`: it pins
the field's type shape, outcome passthrough, and none-honesty — it does not exercise the
`Tcp.Client`/`Tcp.PinnedClient` wirings against a socket, which would need the socket echo fixture
territory outside this contract pair; those wirings are verified by compilation and by reading the wired
implementations.
The field route's resolved-stop leg is not staged here: the fake implements it (outer `none`), the
reader-level stop race for the delimiter path is pinned by RU5, and the four legs all run with an
unresolved stop. The empty-delimiter and other degenerate rules stated in the field docstring are not
scenario-pinned.

**Why:** the field route is `recvSized?`-style honesty: a wired carrier's outcomes pass through with the
caller's context intact and carrier-side retention, and an unwired carrier's `none` stays an honest refusal
that consumes nothing — no silent fallback inside the field route.

## What these scenarios do and do not show

They falsify the named relations on the records the executable prints: a dropped or reordered straddled
byte, a cap that masquerades as end of stream or data, a dropped or re-fetched suffix, a stop that consumes
bytes, or a continuation that loses the restored span fails its comparison. They cannot establish adequacy —
that the scan has no other behavior — and no number of passing runs gets there. The fakes supply scripted
input only; the stop choreography is staged by the scripted `dataThenStop` step, not by a race whose winner
is scheduler-dependent, so no scenario's outcome depends on which thread wins.

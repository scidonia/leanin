# Self-stdio adopted standard streams contract

The public executable is `controls`. Its `--self-stdio` arm drives the process's own standard descriptors as
lazy-adopted async `ConnectedStream` carriers through the public `LeanIn.Runtime.selfStdout` /
`selfStdin` names and the existing `LeanIn.Net.Pipe.connectedStream` record:

```
controls --self-stdio <SS5|SS6|SS7|SS8> [SS7 untouched|adopted] (SS6-read is the SS6 reader side)
```

Each invocation prints one `record:selfstdio|case=<id>|...` line on stdout, using `|`-separated named fields.
The fixture is `tests/self-stdio-contract.sh`; it invokes the public executable and parses each record field
by field and each captured byte stream with a token grammar parser. No network service, model or live clock
is reached: the only operating-system inputs are local pipes the shell wires between the fixture and the driver
processes, temporary files, and the driver's own `/proc/self` state. **Mock shape: none** — SS6's child is the
same public `controls` executable at its public boundary, not a mock.

Build the executable once, then run one scenario:

```sh
nix develop -c lake build controls
nix develop -c bash tests/self-stdio-contract.sh SS5
nix develop -c bash tests/self-stdio-contract.sh SS6
nix develop -c bash tests/self-stdio-contract.sh SS7
nix develop -c bash tests/self-stdio-contract.sh SS8
```

## Records

```
record:selfstdio|case=SS5|writers=4|sendsPerWriter=8|totalSends=32|writer0Order=<list>|writer1Order=<list>|writer2Order=<list>|writer3Order=<list>|completedSends=<n>|complete=<yes|no>
record:selfstdio|case=SS6|role=parent|sent=<hex>|sentBytes=<n>|written=<n>
record:selfstdio|case=SS6|role=reader|read=<hex>|readBytes=<n>|chunks=<n>|recvPresent=<yes|no>
record:selfstdio|case=SS7|variant=untouched|detector=proc-self-fdinfo-1-flags|flagsBefore=<octal>|flagsAfter=<octal>|nonblockBefore=<present|absent>|nonblockAfter=<present|absent>|touched=no
record:selfstdio|case=SS7|variant=adopted|detector=proc-self-fdinfo-1-flags|flagsBefore=<octal>|flagsAfter=<octal>|nonblockBefore=<present|absent>|nonblockAfter=<present|absent>|noCarrierVoice=<yes|no>|loopContext=<n>|firstContext=<n|none>|secondContext=<n|none>|sameContext=<yes|no>|fdCountFirst=<n>|fdCountSecond=<n>|sameFdCount=<yes|no>
record:selfstdio|case=SS8|sends=8|bytesWritten=<n>|completed=<n>|expectedBytes=<n>|shutdown=<ok|failed>|stopped=<yes|no>
```

The shell binds every compared value to its named field and rejects a missing, repeated, reordered, empty or
malformed field. Exit statuses: `0` the scenario's `Then` holds; `1` the scenario's own `Then` failed (a named
field relation did not hold, or the driver reported its own scenario assertion failed); `2` a setup condition
before the assertion (the executable is missing, an invocation failed, the watchdog expired, a record is
missing/repeated/malformed, or an affirmative control was false). The watchdog bounds a hang only and is never
the scenario's result.

## Base observation (all four scenarios)

The nominated base is `2383ea7f4b52a94f7ff8eeee8204128ad206a521`. In an isolated copy made outside the repository
with `git archive 2383ea7f4b52a94f7ff8eeee8204128ad206a521 | tar -x -C <temp dir>` and
`nix develop -c lake build controls` green:

* **Absent mode under any name, and its in-run affirmative signature.** The intended boundary — a LeanIn
  program's own fd 0/1/2 as lazy-adopted async carriers driven at `controls --self-stdio` — does not exist at
  base. At base `controls --self-stdio <id>` for each of `SS5`, `SS6`, `SS7`, `SS8` falls through the dispatcher
  to the default bridge-control path: the invocation exits `0`, prints `controls for the bridge axioms` as its
  first line (28 stdout lines), and contains zero `record:selfstdio|case=` lines. The banner is the affirmative
  signature that the executable ran and routed to the default path; the absence signal is that content, not an
  exit status. No manufactured cut is staged.
* **Equivalent-exposure search with its affirmative control.** On the pristine isolated base tree,
  `grep -RIn -- 'selfStd' LeanIn c tests` exited `1` with zero matches, while the same search form found the
  existing neighboring boundaries: `grep -RIn -- 'connectedStream' LeanIn c tests` exited `0` with 126 matches
  (for example `LeanIn/Exe/BufReaderTest.lean:475`) and `grep -RIn -- 'Pipe.End.adopt' LeanIn c tests` exited `0`
  with 50 matches (for example `LeanIn/Exe/BufReaderTest.lean:479`). The search method therefore finds existing
  exposure, and the child-process stdio ends and adopted pipe pairs it finds are different boundaries, not this
  one under another name.
* **Run-level affirmative control, same invocation.** `NETUV_RAW_CHECK=1 nix develop -c lake exe controls
  --raw-registry` exited `0` with its tail
  `raw registry: register/take/no-double-take/replace/withdraw, live count 0 -- ok`, proving the fixture's
  executable path and harness machinery work at the same revision where the `--self-stdio` mode is absent.
* **The drafted fixture at base.** Running the fixture against the isolated base copy for each of `SS5`–`SS8`
  exits `2` with `expected exactly one record:selfstdio|case=<id>| line, found 0` and an output excerpt beginning
  `controls for the bridge axioms` — the recorded absent-mode shape (no record, driver exit `0`), never a `Then`
  failure and never an assertion red. No pre-fix red is manufactured for this `new surface`; the approved
  contract is pinned and green on the final bytes.

**Reachability:** `new surface` (all four scenarios).

## SS5 — concurrent-writer whole-send atomicity

**Actor.** One `controls --self-stdio SS5` process whose four concurrent carrier tasks each perform eight sends
of a fixed token `W<k>:<seq>:<16-char payload>:END\n` through `selfStdout` (the `ConnectedStream` write path),
with payload `p<k>s<seq>` right-padded with `.` to 16 characters.

**Boundary.** The driver process's real fd 1, captured by the fixture's stdout file — external to the runtime's
own accounting.

**Given.** The driver allocates a one-worker executor, adopts `selfStdout`, spawns four concurrent carrier tasks,
and each task sends its eight tokens as separate whole sends.

**When.** The fixture runs `nix develop -c bash tests/self-stdio-contract.sh SS5`, which invokes
`.lake/build/bin/controls --self-stdio SS5` with stdout captured and parses every captured line.

**Then.** The captured byte stream contains exactly 32 whole token lines and no split or malformed line: each
line parses into writer index `0..3`, seq `0..7`, and the exact 16-character payload for that writer and seq;
per writer the captured seqs are strictly increasing `0..7` (per-writer FIFO preserved); the grammar violation
list is empty; and the driver's record corroborates the capture — `writers=4`, `sendsPerWriter=8`,
`totalSends=32`, `completedSends=32`, `complete=yes`, and each `writer<k>Order` equals the byte-level parsed seq
list for writer `k`. The fixture derives the record's order fields and values from the captured stream itself,
so a near-miss that keeps the tokens but breaks a per-writer ordering or count relation fails.

**Detector bindings.** The grammar parser binds writer index, seq and payload to each line; a per-writer
monotonicity check accumulates violations; the total token count is bound to 32; `VIOLATIONS` is bound to empty;
then the record's `writers`, `sendsPerWriter`, `totalSends`, `completedSends`, `complete` and `writer0Order`
through `writer3Order` fields are bound.

**Affirmative control, same run.** The fixture feeds a deliberately split synthetic stream — one token cut
mid-payload and interleaved with another token's bytes — through the same parser and requires the split-detector
to flag it; a parser that failed to flag it is a false affirmative control and a setup failure. This shared split
control also guards SS8's grammar parse.

**Why.** Concurrent writers must interleave whole sends without splitting a payload or breaking per-writer FIFO
order; asserting the parsed stream's per-writer monotonicity and the record's order fields is the contract's
ordering pin.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base
`controls --self-stdio SS5` produced the bridge banner and no `record:selfstdio|case=SS5|` line. **Mock shape:**
none. **Focused command:** `nix develop -c bash tests/self-stdio-contract.sh SS5` (after
`nix develop -c lake build controls`).

## SS6 — a child reads what the parent writes through the real fd 1 and its own real fd 0

**Actor.** Two processes wired by the fixture shell: `controls --self-stdio SS6` (parent; adopts `selfStdout`
and sends one fixed payload line) piped into `controls --self-stdio SS6-read` (child; adopts `selfStdin` and
reads its real fd 0 until end of stream).

**Boundary.** Parent's real fd 1 → OS pipe → child's real fd 0; nothing in-process connects them, so a shadow
connection cannot satisfy the outcome.

**Given.** The parent sends `SS6-PARENT-PAYLOAD-0123456789abcdef\n` (36 bytes) through `selfStdout` and then
prints its record line on the same stdout; the child reads through `selfStdin` and prints its own record line on
its stdout.

**When.** The fixture runs `nix develop -c bash tests/self-stdio-contract.sh SS6`, which pipes
`.lake/build/bin/controls --self-stdio SS6` into `.lake/build/bin/controls --self-stdio SS6-read` and parses the
child's reader record and the parent record carried in the child's read bytes.

**Then.** The child's reader record is `role=reader`, `chunks >= 1`, `recvPresent=yes`, and its bytes are fully
accounted to two named sources:

* the first `sentBytes` bytes of the child's `read=<hex>` are byte-equal to the parent's `sent=<hex>` field
  (a near-miss that preserves length but changes content fails);
* the remainder of `read=<hex>` is byte-equal to the parent's own captured record line's bytes plus its newline,
  re-derived from the parent record line found in the child's read bytes (never retyped);
* `readBytes` equals `sentBytes` plus the parent record line's length (including its newline).

The parent record itself binds `role=parent`, `sent` equals the fixed payload's hex, `sentBytes` equals the
decoded `sent` length (`36`), and `written` equals `sentBytes`. Every byte the child received is accounted to
the parent's sent bytes or the parent's record line.

**Detector bindings.** `parse_reader_record` binds `role`, `read`, `readBytes`, `chunks`, `recvPresent`, validates
lowercase even-length hex, `readBytes` against the decoded hex length, `chunks >= 1` and `recvPresent=yes`; the
parent record binds `role`, `sent`, `sentBytes`, `written`; the main path binds the reader `read` prefix to the
parent `sent` field, the remainder to the parent record line, and `readBytes` to the full accounting sum.

**Affirmative control, same run.** The fixture runs `printf 'SS6-PARENT-PAYLOAD-0123456789abcdef\n' | controls
--self-stdio SS6-read` — the reader mode reading the identical payload from plain shell printf into its real
fd 0, with no adoption on the source side — through the same reader record detector. The control must report
`read` hex exactly equal to the payload hex, `readBytes=36`, `chunks >= 1` and `recvPresent=yes`. This proves the
reader mode, hex comparison and record parsing work while the parent-side adoption is the only difference in the
main path; a failed control is a setup failure.

**Why.** The adopted self streams must carry actual bytes across the process's real standard descriptors, not
an in-process shadow, and the reader must report every byte it actually received from its real fd 0.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base
`controls --self-stdio SS6` produced the bridge banner and no `record:selfstdio|case=SS6|` line. **Mock shape:**
none. **Focused command:** `nix develop -c bash tests/self-stdio-contract.sh SS6` (after
`nix develop -c lake build controls`).

## SS7 — lazy-adoption cost: untouched fd 1 never becomes nonblocking, adopted fd 1 does

**Actor.** Two driver invocations in one fixture run: `controls --self-stdio SS7 untouched` and
`controls --self-stdio SS7 adopted`, each self-observing `/proc/self/fdinfo/1`'s `flags:` field through the
approved `/proc` detector (O_NONBLOCK bit, `0o4000`).

**Boundary.** The process's own kernel-visible fd 1 state — external to any runtime bookkeeping, which is the
point: no runtime counter exists, and none was added.

**Given.** The untouched invocation never awaits the self-stdio surface; the adopted invocation first probes the
no-carrier refusal on the main thread, then adopts `selfStdout` twice under a carrier loop. Both invocations have
their stdout redirected to a local temporary file.

**When.** The fixture runs `nix develop -c bash tests/self-stdio-contract.sh SS7`, invoking
`.lake/build/bin/controls --self-stdio SS7 untouched` and `.lake/build/bin/controls --self-stdio SS7 adopted`,
and binds each record's named fields with the same detector.

**Then.** For `untouched`: `variant=untouched`, `detector=proc-self-fdinfo-1-flags`, `nonblockBefore=absent`,
`nonblockAfter=absent`, `touched=no`, and the independently derived O_NONBLOCK bit from the octal
`flagsBefore`/`flagsAfter` fields is absent before and after (no dup, no pipe-open, no adoption). For `adopted`:
`variant=adopted`, `detector=proc-self-fdinfo-1-flags`, `nonblockBefore=absent` then `nonblockAfter=present`
(and the independently derived O_NONBLOCK bit transitions absent → present), `noCarrierVoice=yes`,
`sameContext=yes` with `firstContext` and `secondContext` both decimal and equal (the same stored connection, no
re-adoption), and the descriptor count is stable across the second await — `sameFdCount=yes` and
`fdCountFirst == fdCountSecond`.

**Detector bindings.** Named record fields only: `variant`, `detector`, `flagsBefore`, `flagsAfter`,
`nonblockBefore`/`nonblockAfter` (with the raw octal `flagsBefore`/`flagsAfter` independently parsed for the
`0o4000` bit), `touched`, `noCarrierVoice`, `loopContext`, `firstContext`, `secondContext`, `sameContext`,
`fdCountFirst`/`fdCountSecond`, `sameFdCount`.

**Affirmative control, same run.** The adopted variant is the presence control for the same detector in the same
invocation: the untouched variant's absence is meaningful because the identical detector and flag-bit derivation
read `present` after adoption, and `sameContext=yes` with equal `firstContext`/`secondContext` shows the repeat
adoption re-used the stored connection.

**Why.** Lazy adoption promises that a program which never awaits the self end performs no adoption and leaves
the kernel-visible fd state untouched, while the first await adopts once and every later await re-uses the same
connection without allocating another descriptor.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base
`controls --self-stdio SS7` produced the bridge banner and no `record:selfstdio|case=SS7|` line. **Mock shape:**
none. **Focused command:** `nix develop -c bash tests/self-stdio-contract.sh SS7` (after
`nix develop -c lake build controls`).

## SS8 — shutdown drain: every queued send settles before the carrier stops

**Actor.** One `controls --self-stdio SS8` process: it starts a carrier, queues eight concurrent sends
`D8:<seq>:<16-char payload>:END\n` (payload `d<seq>` right-padded with `.` to 16 characters) through
`selfStdout`, awaits every send's completion, then stops the carrier.

**Boundary.** The process's real fd 1 captured by the fixture, plus the driver's own record line.

**Given.** The driver starts one carrier and queues eight concurrent send tasks; each send writes one whole
token; the driver awaits all eight before stopping and joining the carrier.

**When.** The fixture runs `nix develop -c bash tests/self-stdio-contract.sh SS8`, which invokes
`.lake/build/bin/controls --self-stdio SS8` with stdout captured and parses the record and the captured token
stream.

**Then.** The record binds `sends=8`, `completed=8`, `expectedBytes` and `bytesWritten` equal to the summed
grammar token bytes (`208`, derived from the eight `D8` tokens), `shutdown=ok`, and `stopped=yes`; the captured
stream parses as exactly 8 whole `D8` tokens with seqs `0..7` each appearing once, matching payloads, and an
empty grammar violation list. A bounded fixture timeout is only a hang bound: expiry is reported as a setup
failure to reach the `Then`, never as the `Then`'s evidence.

**Detector bindings.** The record's `sends`, `completed`, `bytesWritten`, `expectedBytes`, `shutdown`, and
`stopped` fields are bound to their named values, with the summed byte count derived from the token grammar; the
captured stream is bound to 8 whole tokens with the `D8` grammar parser and its violation list to empty.

**Affirmative control, same run.** The shared split control (SS5's detector control, run for the `D8` grammar)
exercises the same grammar parser on a cut-mid-payload interleaved stream and requires it to flag the split;
SS8's own affirmative content is the record fields `completed=8` and `shutdown=ok` being read by the same
field-binding reader the base run-level control proves works.

**Why.** Sends queued on the adopted self stdout must all complete and land on the process's real fd 1 before
the carrier loop stops and joins, so shutdown does not drop an in-flight send.

**Reachability:** `new surface`. **Base observation:** see the shared base observation above; at base
`controls --self-stdio SS8` produced the bridge banner and no `record:selfstdio|case=SS8|` line. **Mock shape:**
none. **Focused command:** `nix develop -c bash tests/self-stdio-contract.sh SS8` (after
`nix develop -c lake build controls`).
